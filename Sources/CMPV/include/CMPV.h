#ifndef MPVCORE_CMPV_H
#define MPVCORE_CMPV_H

#include "MPVCoreBridge.h"

#if defined(__APPLE__)
#include <Libmpv/client.h>
#include <Libmpv/stream_cb.h>
#else
#include <mpv/client.h>
#include <mpv/stream_cb.h>
#endif

#endif
