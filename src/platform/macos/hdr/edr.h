#pragma once
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

// Limited-range P010, BT.2020 non-constant luminance, then ST 2084 EOTF.
// SCK canonical HDR encodes desktop white at 203 cd/m². Use linear 2020
// throughout and let ColorSync map the primaries to the local display.
static NSString *const RDShader =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Vertex { float4 position [[position]]; float2 uv; };\n"
    "vertex Vertex fullscreen(uint id [[vertex_id]]) {\n"
    "    float2 uv = float2((id << 1) & 2, id & 2);\n"
    "    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};\n"
    "}\n"
    "fragment half4 pqToEDR(Vertex in [[stage_in]], texture2d<float> y [[texture(0)]],\n"
    "        texture2d<float> uv [[texture(1)]], constant float& headroom [[buffer(0)]]) {\n"
    "    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    float luma = (y.sample(s, in.uv).r * (65535.0 / 64.0) - 64.0) / 876.0;\n"
    "    float2 left = in.uv + float2(0.25 / uv.get_width(), 0);\n"
    "    float2 c = (uv.sample(s, left).rg * (65535.0 / 64.0) - 512.0) / 896.0;\n"
    "    float3 rgb = luma + float3(1.4746 * c.y, -0.164553 * c.x - 0.571353 * c.y, 1.8814 * c.x);\n"
    "    float3 p = pow(saturate(rgb), float3(32.0 / 2523.0));\n"
    "    float3 linear = pow(max(p - 3424.0 / 4096.0, 0.0) / (2413.0 / 128.0 - 2392.0 / 128.0 * p),\n"
    "                        float3(16384.0 / 2610.0)) * (10000.0 / 203.0);\n"
    "    float peak = max(max(linear.r, linear.g), linear.b);\n"
    "    float knee = mix(0.70, 0.90, smoothstep(1.0, 2.0, headroom)) * headroom;\n"
    "    if (peak > knee) {\n"
    "        float span = headroom - knee;\n"
    "        float d = peak - knee;\n"
    "        linear *= (knee + span * d / (span + d)) / peak;\n"
    "    }\n"
    "    return half4(half3(linear), 1.0h);\n"
    "}\n";

@interface RDHDRRenderer : NSObject {
    id<MTLRenderPipelineState> _pipeline;
    id<MTLCommandQueue> _commands;
    CVMetalTextureCacheRef _cache;
}
@property(nonatomic, readonly) id<MTLDevice> device;
@property(atomic) BOOL failed;
@end

@implementation RDHDRRenderer
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _device = MTLCreateSystemDefaultDevice();
    if (!_device) return nil;
    NSError *error = nil;
    id<MTLLibrary> library = [_device newLibraryWithSource:RDShader options:nil error:&error];
    if (!library) return nil;
    MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
    pipeline.vertexFunction = [library newFunctionWithName:@"fullscreen"];
    pipeline.fragmentFunction = [library newFunctionWithName:@"pqToEDR"];
    pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    _pipeline = [_device newRenderPipelineStateWithDescriptor:pipeline error:&error];
    _commands = [_device newCommandQueue];
    if (!_pipeline || !_commands || CVMetalTextureCacheCreate(NULL, NULL, _device, NULL, &_cache))
        return nil;
    return self;
}

- (void)dealloc {
    if (_cache) CFRelease(_cache);
}

- (id)texture:(CVPixelBufferRef)image plane:(size_t)plane {
    CVMetalTextureRef texture = NULL;
    MTLPixelFormat format = plane ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm;
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, image, NULL, format,
            CVPixelBufferGetWidthOfPlane(image, plane), CVPixelBufferGetHeightOfPlane(image, plane),
            plane, &texture)) return nil;
    return CFBridgingRelease(texture);
}

- (BOOL)draw:(id)frame on:(CAMetalLayer *)layer headroom:(float)headroom {
    CVPixelBufferRef image = (__bridge CVPixelBufferRef)frame;
    id y = [self texture:image plane:0], uv = [self texture:image plane:1];
    if (!y || !uv) return NO;
    id<CAMetalDrawable> drawable = layer.nextDrawable;
    if (!drawable) return NO;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> buffer = [_commands commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return NO;
    [encoder setRenderPipelineState:_pipeline];
    [encoder setFragmentTexture:CVMetalTextureGetTexture((__bridge CVMetalTextureRef)y) atIndex:0];
    [encoder setFragmentTexture:CVMetalTextureGetTexture((__bridge CVMetalTextureRef)uv) atIndex:1];
    [encoder setFragmentBytes:&headroom length:sizeof(headroom) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [buffer presentDrawable:drawable];
    // The pixel buffer pool may recycle its IOSurface immediately after release.
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> command) {
        if (command.status == MTLCommandBufferStatusError) self.failed = YES;
        (void)frame; (void)y; (void)uv;
    }];
    [buffer commit];
    return YES;
}
@end
