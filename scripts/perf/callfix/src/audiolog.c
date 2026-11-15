// Logs Core Audio tap and aggregate device calls, then calls the real ones.
// Loaded with DYLD_INSERT_LIBRARIES; writes to $HOBOLA_AUDIOLOG.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <mach/mach_time.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
  __attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_##_replacee \
  __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&_replacement, (const void *)(unsigned long)&_replacee };

extern OSStatus AudioHardwareCreateProcessTap(void *description, AudioObjectID *outTapID);
extern OSStatus AudioHardwareDestroyProcessTap(AudioObjectID tapID);

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static double nowms(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6; }
static void out(const char *fn, unsigned id, OSStatus st, double ms, const char *extra) {
  const char *path = getenv("HOBOLA_AUDIOLOG"); if (!path) return;
  struct timeval tv; gettimeofday(&tv, NULL);
  pthread_mutex_lock(&lock);
  FILE *f = fopen(path, "a");
  if (f) { fprintf(f, "%ld.%03d\t%s\tid=%u\tstatus=%d\t%.1f ms\t%s\t%s\n", (long)tv.tv_sec, (int)(tv.tv_usec / 1000), fn, id, (int)st, ms,
                   pthread_main_np() ? "MAIN-THREAD" : "background", extra ? extra : ""); fclose(f); }
  pthread_mutex_unlock(&lock);
}

static OSStatus my_CreateProcessTap(void *d, AudioObjectID *o) { double t = nowms(); OSStatus s = AudioHardwareCreateProcessTap(d, o); out("CreateProcessTap", o ? *o : 0, s, nowms() - t, NULL); return s; }
static OSStatus my_DestroyProcessTap(AudioObjectID id) { double t = nowms(); OSStatus s = AudioHardwareDestroyProcessTap(id); out("DestroyProcessTap", id, s, nowms() - t, NULL); return s; }
static OSStatus my_CreateAggregate(CFDictionaryRef d, AudioObjectID *o) {
  char name[128] = ""; CFStringRef n = d ? CFDictionaryGetValue(d, CFSTR(kAudioAggregateDeviceNameKey)) : NULL;
  if (n && CFGetTypeID(n) == CFStringGetTypeID()) CFStringGetCString(n, name, sizeof name, kCFStringEncodingUTF8);
  double t = nowms(); OSStatus s = AudioHardwareCreateAggregateDevice(d, o); out("CreateAggregateDevice", o ? *o : 0, s, nowms() - t, name); return s; }
static OSStatus my_DestroyAggregate(AudioObjectID id) { double t = nowms(); OSStatus s = AudioHardwareDestroyAggregateDevice(id); out("DestroyAggregateDevice", id, s, nowms() - t, NULL); return s; }

DYLD_INTERPOSE(my_CreateProcessTap, AudioHardwareCreateProcessTap)
DYLD_INTERPOSE(my_DestroyProcessTap, AudioHardwareDestroyProcessTap)
DYLD_INTERPOSE(my_CreateAggregate, AudioHardwareCreateAggregateDevice)
DYLD_INTERPOSE(my_DestroyAggregate, AudioHardwareDestroyAggregateDevice)
