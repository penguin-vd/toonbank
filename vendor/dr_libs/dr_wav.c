/* The one translation unit that holds dr_wav's implementation. */
#define DR_WAV_IMPLEMENTATION
#define DR_WAV_NO_STDIO /* files are read by Zig; dr_wav only decodes from memory */
#include "dr_wav.h"
