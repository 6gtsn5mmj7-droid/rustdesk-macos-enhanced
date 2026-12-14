#pragma once
#import <VideoToolbox/VideoToolbox.h>

// The wire format is defined only for video-range P010, BT.2020 non-constant
// luminance and ST 2084. Never label an SDR or P3 buffer as that format.
static inline bool RDIsPQ(CVPixelBufferRef image) {
    if (!image || CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        return false;
    NSDictionary *tags = CFBridgingRelease(CVBufferCopyAttachments(image, kCVAttachmentMode_ShouldPropagate));
    return [tags[(__bridge id)kCVImageBufferColorPrimariesKey] isEqual:(__bridge id)kCVImageBufferColorPrimaries_ITU_R_2020]
        && [tags[(__bridge id)kCVImageBufferTransferFunctionKey] isEqual:(__bridge id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ]
        && [tags[(__bridge id)kCVImageBufferYCbCrMatrixKey] isEqual:(__bridge id)kCVImageBufferYCbCrMatrix_ITU_R_2020];
}

static inline bool RDValidSize(size_t width, size_t height) {
    return width > 0 && height > 0 && width <= 8192 && height <= 8192
        && !((width | height) & 1) && width * height <= 33554432;
}
