/* Inputs to zig translate-c. Keep platform ioctl details out of the C ABI. */
#include "laccolith_sys.h"
#include <sys/ioctl.h>

enum { LACCOLITH_TIOCSCTTY = TIOCSCTTY };
