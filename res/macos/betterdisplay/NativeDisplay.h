#include <stdbool.h>
#include <stdint.h>

void *_Nullable RDCreateDisplay(uint32_t slot, uint32_t serial, uint32_t *_Nonnull displayID);
bool RDApplyMode(void *_Nonnull handle, uint32_t width, uint32_t height, bool retina, uint32_t hz, bool hdr);
bool RDCanRequestHDR(void);
int32_t RDDisplayHDRState(uint32_t displayID);
void RDReleaseDisplay(void *_Nonnull handle);
