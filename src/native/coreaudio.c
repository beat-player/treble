/* CoreAudio output for the player.
 *
 * An AudioUnit render callback runs on a real time thread, where calling back
 * into Lua would be unsafe. So the audio goes through a ring this file owns: Lua
 * pushes frames in, the callback pulls them out, and nothing but C runs on the
 * audio thread.
 */

#include <TargetConditionals.h>
#include <AudioToolbox/AudioToolbox.h>
#if !TARGET_OS_IPHONE
#include <CoreAudio/CoreAudio.h>
#endif

#if TARGET_OS_IPHONE
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#endif

#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Asking for this instead of a device id renders without hardware. */
#define TREBLE_CORE_NO_DEVICE 0xFFFFFFFFu

/* Room for about three quarters of a second at 44.1 kHz. */
#define TREBLE_CORE_CAPACITY_FRAMES (1u << 15)

typedef struct treble_core {
	AudioUnit unit;
	unsigned int channels;
	unsigned int capacityFrames;
	short* ring;
	volatile uint32_t writeIndex; /* Frames pushed by Lua. */
	volatile uint32_t readIndex;  /* Frames pulled by the audio thread. */
	double sampleRate;
	volatile int isRunning;
#if TARGET_OS_IPHONE
	struct treble_core* next;
	volatile int isInterrupted; /* The system stopped us; resume when it says so. */
	volatile int needsReopen;   /* The unit is gone; Lua must close and open again. */
#endif
} treble_core;

void treble_core_close(void* handle);

#if TARGET_OS_IPHONE
/* iOS has no output device picker: there is one route, chosen by the system, and
 * the RemoteIO unit is the only way to render to it. The audio session is told
 * what kind of audio we are before the unit starts, because without a playback
 * category a phone call or the silent switch leaves the stream with nothing to
 * do. The Objective-C calls go through the runtime so this file stays plain C,
 * and the notification observer is a class made at run time for the same
 * reason: there is no Objective-C compiler in this build. */

extern void* const AVAudioSessionCategoryPlayback;

static pthread_mutex_t treble_core_lock = PTHREAD_MUTEX_INITIALIZER;
static treble_core* treble_cores = NULL;
static id treble_observer = nil;

static id treble_core_string(const char* text)
{
	Class cls = (Class)objc_getClass("NSString");

	if (cls == NULL) {
		return nil;
	}

	return ((id (*)(id, SEL, const char*))objc_msgSend)((id)cls,
		sel_registerName("stringWithUTF8String:"), text);
}

static id treble_core_session(void)
{
	Class cls = (Class)objc_getClass("AVAudioSession");

	if (cls == NULL) {
		return nil;
	}

	return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("sharedInstance"));
}

/* Makes sure the session is a playback session and is active. Returns 0 when the
 * system refused, which is a reason to fail an open rather than start a unit that
 * will stay silent. */
static int treble_core_session_activate_direct(void)
{
	id session = treble_core_session();
	id error = nil;
	BOOL ok;

	if (session == nil) {
		return 0;
	}

	ok = ((BOOL (*)(id, SEL, id, unsigned long, id*))objc_msgSend)(session,
		sel_registerName("setCategory:withOptions:error:"),
		(id)AVAudioSessionCategoryPlayback, 0, &error);
	if (!ok) {
		return 0;
	}

	ok = ((BOOL (*)(id, SEL, BOOL, id*))objc_msgSend)(session,
		sel_registerName("setActive:error:"), YES, &error);

	return ok ? 1 : 0;
}

static void treble_core_activate_work(void* context)
{
	*(int*)context = treble_core_session_activate_direct();
}

/* UIKit and AVAudioSession are main-thread affairs; Lua runs on a thread of its
 * own, so the session work is hopped over with dispatch_sync_f. The notification
 * handlers already run their resume on the main thread and land in the direct
 * function through pthread_main_np. */
static int treble_core_session_activate(void)
{
	int ok;

	if (pthread_main_np()) {
		return treble_core_session_activate_direct();
	}

	ok = 0;
	dispatch_sync_f(dispatch_get_main_queue(), &ok, treble_core_activate_work);

	return ok;
}

static void treble_core_deactivate_direct(void)
{
	id session = treble_core_session();
	id error = nil;

	if (session == nil) {
		return;
	}

	((BOOL (*)(id, SEL, BOOL, id*))objc_msgSend)(session,
		sel_registerName("setActive:error:"), NO, &error);
}

static void treble_core_deactivate_work(void* context)
{
	(void)context;
	treble_core_deactivate_direct();
}

static void treble_core_deactivate(void)
{
	if (pthread_main_np()) {
		treble_core_deactivate_direct();
		return;
	}

	dispatch_sync_f(dispatch_get_main_queue(), NULL, treble_core_deactivate_work);
}

static void treble_core_resume(id self, SEL cmd, id argument);

/* The system stops and restarts audio around phone calls, alarms and other
 * interruptions. Began: stop the unit but remember that the stream wants to run.
 * Ended: go back to the main thread, reactivate the session and start the units
 * that were running. A session that will not come back marks the stream broken
 * so the player reopens it at the position it had reached. */
static void treble_core_interruption(id self, SEL cmd, id notification)
{
	id info = ((id (*)(id, SEL))objc_msgSend)(notification, sel_registerName("userInfo"));
	id number = nil;
	int type = -1;

	if (info != nil) {
		number = ((id (*)(id, SEL, id))objc_msgSend)(info, sel_registerName("objectForKey:"),
			treble_core_string("AVAudioSessionInterruptionTypeKey"));
	}

	if (number != nil) {
		type = ((int (*)(id, SEL))objc_msgSend)(number, sel_registerName("intValue"));
	}

	if (type == 1) {
		treble_core* core;

		pthread_mutex_lock(&treble_core_lock);
		for (core = treble_cores; core != NULL; core = core->next) {
			if (core->isRunning) {
				AudioOutputUnitStop(core->unit);
				core->isInterrupted = 1;
			}
		}
		pthread_mutex_unlock(&treble_core_lock);
	} else if (type == 0) {
		/* AVAudioSession wants its activation on the main thread; NSObject's
		 * performSelectorOnMainThread: does that without needing blocks. */
		((void (*)(id, SEL, SEL, id, BOOL))objc_msgSend)(self,
			sel_registerName("performSelectorOnMainThread:withObject:waitUntilDone:"),
			sel_registerName("resumeOnMain:"), nil, NO);
	}
}

static void treble_core_resume(id self, SEL cmd, id argument)
{
	treble_core* core;
	int active = 0;
	int any = 0;

	pthread_mutex_lock(&treble_core_lock);
	for (core = treble_cores; core != NULL; core = core->next) {
		if (core->isInterrupted) {
			any = 1;
			break;
		}
	}
	if (any) {
		active = treble_core_session_activate();
	}

	for (core = treble_cores; core != NULL; core = core->next) {
		if (!core->isInterrupted) {
			continue;
		}

		core->isInterrupted = 0;
		if (core->isRunning && (!active || AudioOutputUnitStart(core->unit) != noErr)) {
			core->needsReopen = 1;
		}
	}
	pthread_mutex_unlock(&treble_core_lock);
}

/* Unplugging the device that was playing moves the route somewhere else. A
 * start on the new route is usually all it needs; if that fails the stream is
 * marked broken and reopened. */
static void treble_core_route_change(id self, SEL cmd, id notification)
{
	id info = ((id (*)(id, SEL))objc_msgSend)(notification, sel_registerName("userInfo"));
	id number = nil;

	if (info != nil) {
		number = ((id (*)(id, SEL, id))objc_msgSend)(info, sel_registerName("objectForKey:"),
			treble_core_string("AVAudioSessionRouteChangeReasonKey"));
	}

	if (number != nil) {
		int reason = ((int (*)(id, SEL))objc_msgSend)(number, sel_registerName("intValue"));

		/* AVAudioSessionRouteChangeReasonOldDeviceUnavailable: the route the
		 * unit was rendering to is gone, so stop and let the main thread start
		 * it again on the new route. */
		if (reason == 2) {
			treble_core* core;

			pthread_mutex_lock(&treble_core_lock);
			for (core = treble_cores; core != NULL; core = core->next) {
				if (core->isRunning && !core->isInterrupted) {
					AudioOutputUnitStop(core->unit);
					core->isInterrupted = 1;
				}
			}
			pthread_mutex_unlock(&treble_core_lock);

			((void (*)(id, SEL, SEL, id, BOOL))objc_msgSend)(self,
				sel_registerName("performSelectorOnMainThread:withObject:waitUntilDone:"),
				sel_registerName("resumeOnMain:"), nil, NO);
		}
	}
}

/* After a media services reset every AudioUnit belongs to a dead audio server,
 * so there is nothing to resume: the player has to reopen the stream. */
static void treble_core_media_reset(id self, SEL cmd, id notification)
{
	treble_core* core;

	pthread_mutex_lock(&treble_core_lock);
	for (core = treble_cores; core != NULL; core = core->next) {
		core->needsReopen = 1;
		core->isRunning = 0;
	}
	pthread_mutex_unlock(&treble_core_lock);
}

static void treble_core_observe(void)
{
	Class cls;
	id observer;
	id center;

	if (treble_observer != nil) {
		return;
	}

	cls = (Class)objc_getClass("TrebleCoreObserver");
	if (cls == NULL) {
		cls = objc_allocateClassPair((Class)objc_getClass("NSObject"), "TrebleCoreObserver", 0);
		if (cls == NULL) {
			return;
		}

		class_addMethod(cls, sel_registerName("handleInterruption:"), (IMP)treble_core_interruption, "v@:@");
		class_addMethod(cls, sel_registerName("handleRouteChange:"), (IMP)treble_core_route_change, "v@:@");
		class_addMethod(cls, sel_registerName("handleMediaReset:"), (IMP)treble_core_media_reset, "v@:@");
		class_addMethod(cls, sel_registerName("resumeOnMain:"), (IMP)treble_core_resume, "v@:@");
		objc_registerClassPair(cls);
	}

	observer = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("new"));
	center = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSNotificationCenter"),
		sel_registerName("defaultCenter"));
	if (observer == nil || center == nil) {
		return;
	}

	((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center,
		sel_registerName("addObserver:selector:name:object:"),
		observer, sel_registerName("handleInterruption:"),
		treble_core_string("AVAudioSessionInterruptionNotification"), nil);
	((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center,
		sel_registerName("addObserver:selector:name:object:"),
		observer, sel_registerName("handleRouteChange:"),
		treble_core_string("AVAudioSessionRouteChangeNotification"), nil);
	((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center,
		sel_registerName("addObserver:selector:name:object:"),
		observer, sel_registerName("handleMediaReset:"),
		treble_core_string("AVAudioSessionMediaServicesWereResetNotification"), nil);

	treble_observer = observer;
}
#endif

static OSStatus treble_core_render(
	void* userData,
	AudioUnitRenderActionFlags* flags,
	const AudioTimeStamp* now,
	UInt32 bus,
	UInt32 frames,
	AudioBufferList* data)
{
	treble_core* core = userData;
	short* out = (short*)data->mBuffers[0].mData;
	uint32_t write = core->writeIndex;
	uint32_t read = core->readIndex;
	uint32_t available = write - read;
	uint32_t toCopy = frames < available ? frames : available;
	UInt32 index;

	if (out == NULL) {
		return noErr;
	}

	for (index = 0; index < toCopy; index++) {
		uint32_t slot = (read + index) % core->capacityFrames;

		memcpy(out + (size_t)index * core->channels,
			core->ring + (size_t)slot * core->channels,
			core->channels * sizeof(short));
	}

	/* A starved callback outputs silence rather than repeating old frames. */
	if (toCopy < frames) {
		memset(out + (size_t)toCopy * core->channels, 0,
			(size_t)(frames - toCopy) * core->channels * sizeof(short));
	}

	core->readIndex = read + toCopy;

	return noErr;
}

/* An AudioDeviceID to render to, or 0 for the default output device. */
void* treble_core_open(double sampleRate, unsigned int channels, unsigned int deviceId)
{
	treble_core* core = calloc(1, sizeof(treble_core));
	AudioComponentDescription description;
	AudioComponent component;
	AudioStreamBasicDescription format;
	AURenderCallbackStruct callback;
	OSStatus result;

	if (core == NULL || channels == 0) {
		free(core);
		return NULL;
	}

	core->channels = channels;
	core->capacityFrames = TREBLE_CORE_CAPACITY_FRAMES;
	core->sampleRate = sampleRate;
	core->ring = calloc((size_t)core->capacityFrames * channels, sizeof(short));

	if (core->ring == NULL) {
		free(core);
		return NULL;
	}

#if TARGET_OS_IPHONE
	/* The session is configured before the unit exists so the route and the
	 * category are settled by the time the unit asks for hardware. */
	if (!treble_core_session_activate()) {
		free(core->ring);
		free(core);
		return NULL;
	}

	treble_core_observe();
#endif

	description.componentType = kAudioUnitType_Output;
#if TARGET_OS_IPHONE
	/* RemoteIO is the only output unit iOS offers; the system picks the route. */
	description.componentSubType = kAudioUnitSubType_RemoteIO;
#else
	/* A machine with no audio hardware falls back to the generic output unit,
	 * which runs the same callback and timing without a device behind it. */
	description.componentSubType = deviceId == TREBLE_CORE_NO_DEVICE
		? kAudioUnitSubType_GenericOutput
		: kAudioUnitSubType_DefaultOutput;
#endif
	description.componentManufacturer = kAudioUnitManufacturer_Apple;
	description.componentFlags = 0;
	description.componentFlagsMask = 0;

	component = AudioComponentFindNext(NULL, &description);
	if (component == NULL) {
		free(core->ring);
		free(core);
		return NULL;
	}

	result = AudioComponentInstanceNew(component, &core->unit);
	if (result != noErr) {
		free(core->ring);
		free(core);
		return NULL;
	}

#if !TARGET_OS_IPHONE
	if (deviceId != 0 && deviceId != TREBLE_CORE_NO_DEVICE) {
		AudioDeviceID device = (AudioDeviceID)deviceId;

		AudioUnitSetProperty(core->unit, kAudioOutputUnitProperty_CurrentDevice,
			kAudioUnitScope_Global, 0, &device, sizeof(device));
	}
#endif

	memset(&format, 0, sizeof(format));
	format.mSampleRate = sampleRate;
	format.mFormatID = kAudioFormatLinearPCM;
	format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	format.mFramesPerPacket = 1;
	format.mChannelsPerFrame = channels;
	format.mBitsPerChannel = 16;
	format.mBytesPerFrame = channels * sizeof(short);
	format.mBytesPerPacket = channels * sizeof(short);

	result = AudioUnitSetProperty(core->unit, kAudioUnitProperty_StreamFormat,
		kAudioUnitScope_Input, 0, &format, sizeof(format));
	if (result != noErr) {
		treble_core_close(core);
		return NULL;
	}

	callback.inputProc = treble_core_render;
	callback.inputProcRefCon = core;

	result = AudioUnitSetProperty(core->unit, kAudioUnitProperty_SetRenderCallback,
		kAudioUnitScope_Input, 0, &callback, sizeof(callback));
	if (result != noErr) {
		treble_core_close(core);
		return NULL;
	}

	if (AudioUnitInitialize(core->unit) != noErr) {
		treble_core_close(core);
		return NULL;
	}

#if TARGET_OS_IPHONE
	pthread_mutex_lock(&treble_core_lock);
	core->next = treble_cores;
	treble_cores = core;
	pthread_mutex_unlock(&treble_core_lock);
#endif

	return core;
}

void treble_core_start(void* handle)
{
	treble_core* core = handle;
	if (core == NULL || core->isRunning) {
		return;
	}

#if TARGET_OS_IPHONE
	if (!treble_core_session_activate()) {
		return;
	}

	pthread_mutex_lock(&treble_core_lock);
	if (core->isRunning) {
		pthread_mutex_unlock(&treble_core_lock);
		return;
	}

	/* A start asked for during a phone call is remembered, not attempted: the
	 * interruption's end handler will start the unit once the call is over. */
	if (core->isInterrupted) {
		core->isRunning = 1;
	} else if (AudioOutputUnitStart(core->unit) == noErr) {
		core->isRunning = 1;
	}
	pthread_mutex_unlock(&treble_core_lock);
#else
	if (AudioOutputUnitStart(core->unit) == noErr) {
		core->isRunning = 1;
	}
#endif
}

void treble_core_stop(void* handle)
{
	treble_core* core = handle;
	if (core == NULL || !core->isRunning) {
		return;
	}

#if TARGET_OS_IPHONE
	pthread_mutex_lock(&treble_core_lock);
	if (core->isRunning) {
		AudioOutputUnitStop(core->unit);
		core->isRunning = 0;
	}
	pthread_mutex_unlock(&treble_core_lock);
#else
	AudioOutputUnitStop(core->unit);
	core->isRunning = 0;
#endif
}

/* Frames the ring can take right now. */
unsigned int treble_core_avail(const void* handle)
{
	const treble_core* core = handle;
	uint32_t queued;

	if (core == NULL) {
		return 0;
	}

	queued = core->writeIndex - core->readIndex;

	return core->capacityFrames - queued;
}

/* Frames pushed in but not rendered yet, which is the playback position's clock. */
unsigned int treble_core_delay(const void* handle)
{
	const treble_core* core = handle;

	if (core == NULL) {
		return 0;
	}

	return (unsigned int)(core->writeIndex - core->readIndex);
}

unsigned int treble_core_write(void* handle, const short* samples, unsigned int frames)
{
	treble_core* core = handle;
	uint32_t write;
	uint32_t available;
	unsigned int index;

	if (core == NULL) {
		return 0;
	}

	write = core->writeIndex;
	available = core->capacityFrames - (write - core->readIndex);
	if (frames > available) {
		frames = available;
	}

	for (index = 0; index < frames; index++) {
		uint32_t slot = (write + index) % core->capacityFrames;

		memcpy(core->ring + (size_t)slot * core->channels,
			samples + (size_t)index * core->channels,
			core->channels * sizeof(short));
	}

	core->writeIndex = write + frames;

	return frames;
}

/* Throws away what is queued, which is what a seek or a skip needs. */
void treble_core_flush(void* handle)
{
	treble_core* core = handle;
	if (core == NULL) {
		return;
	}

	core->readIndex = core->writeIndex;
}

void treble_core_close(void* handle)
{
	treble_core* core = handle;
	if (core == NULL) {
		return;
	}

#if TARGET_OS_IPHONE
	{
		treble_core** link;
		int remaining = 0;
		int deactivate;

		pthread_mutex_lock(&treble_core_lock);
		for (link = &treble_cores; *link != NULL; link = &(*link)->next) {
			if (*link == core) {
				*link = core->next;
				break;
			}
		}
		remaining = treble_cores != NULL;
		if (core->unit != NULL) {
			AudioOutputUnitStop(core->unit);
			AudioUnitUninitialize(core->unit);
			AudioComponentInstanceDispose(core->unit);
			core->unit = NULL;
		}
		deactivate = !remaining;
		pthread_mutex_unlock(&treble_core_lock);

		/* The session goes on the main thread, so it must not hold the lock:
		 * the notification handlers on the main thread take that lock too. */
		if (deactivate) {
			treble_core_deactivate();
		}
	}
#else
	if (core->unit != NULL) {
		AudioOutputUnitStop(core->unit);
		AudioUnitUninitialize(core->unit);
		AudioComponentInstanceDispose(core->unit);
		core->unit = NULL;
	}
#endif

	free(core->ring);
	free(core);
}

/* Nonzero when the unit died underneath the stream (a media services reset or
 * a route that would not restart) and Lua has to close and reopen it. */
int treble_core_poll(void* handle)
{
	treble_core* core = handle;

	if (core == NULL) {
		return 1;
	}

#if TARGET_OS_IPHONE
	return core->needsReopen != 0;
#else
	return 0;
#endif
}

#if !TARGET_OS_IPHONE
/* Recording. An AudioQueue converts to the format that was asked for, and calls
 * back on a thread of its own, which puts the samples into a ring for Lua. */

#define TREBLE_INPUT_BUFFERS 4
#define TREBLE_INPUT_SILENT_NS 1000000000ull

typedef struct treble_input {
	AudioQueueRef queue;
	unsigned int channels;
	unsigned int capacityFrames;
	short* ring;
	_Atomic uint32_t writeIndex;
	_Atomic uint32_t readIndex;
	_Atomic int isClosing;
	_Atomic uint64_t calledAt; /* 0 before the first samples. */
} treble_input;

static void treble_input_callback(
	void* userData,
	AudioQueueRef queue,
	AudioQueueBufferRef buffer,
	const AudioTimeStamp* start,
	UInt32 packets,
	const AudioStreamPacketDescription* descriptions)
{
	treble_input* input = userData;
	uint32_t frames = buffer->mAudioDataByteSize / (input->channels * sizeof(short));
	uint32_t write = input->writeIndex;
	uint32_t room = input->capacityFrames - (write - input->readIndex);
	const short* samples = buffer->mAudioData;
	uint32_t index;

	(void)start;
	(void)packets;
	(void)descriptions;

	input->calledAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

	if (frames > room) {
		/* The reader is late. What is new gets lost. */
		frames = room;
	}

	for (index = 0; index < frames; index++) {
		uint32_t slot = (write + index) % input->capacityFrames;

		memcpy(input->ring + (size_t)slot * input->channels,
			samples + (size_t)index * input->channels,
			input->channels * sizeof(short));
	}

	input->writeIndex = write + frames;

	if (!input->isClosing) {
		AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
	}
}

void treble_input_close(void* handle)
{
	treble_input* input = handle;
	if (input == NULL) {
		return;
	}

	input->isClosing = 1;
	if (input->queue != NULL) {
		/* Waits for the callback. */
		AudioQueueStop(input->queue, true);
		AudioQueueDispose(input->queue, true);
	}

	free(input->ring);
	free(input);
}

/* Records from the device with this UID, or from the default one. */
void* treble_input_open(double sampleRate, unsigned int channels, const char* device, int* error)
{
	treble_input* input = calloc(1, sizeof(treble_input));
	AudioStreamBasicDescription format;
	UInt32 bytes;
	int index;

	*error = -1;
	if (input == NULL || channels == 0) {
		free(input);
		return NULL;
	}

	/* A power of two, as the indexes wrap around, and more than half a second. */
	input->capacityFrames = 1u << 12;
	while (input->capacityFrames < sampleRate / 2) {
		input->capacityFrames <<= 1;
	}
	input->channels = channels;
	input->ring = calloc((size_t)input->capacityFrames * channels, sizeof(short));
	if (input->ring == NULL) {
		free(input);
		return NULL;
	}

	memset(&format, 0, sizeof(format));
	format.mSampleRate = sampleRate;
	format.mFormatID = kAudioFormatLinearPCM;
	format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	format.mFramesPerPacket = 1;
	format.mChannelsPerFrame = channels;
	format.mBitsPerChannel = 16;
	format.mBytesPerFrame = channels * sizeof(short);
	format.mBytesPerPacket = channels * sizeof(short);

	*error = AudioQueueNewInput(&format, treble_input_callback, input, NULL, NULL, 0, &input->queue);
	if (*error != noErr) {
		treble_input_close(input);
		return NULL;
	}

	if (device != NULL) {
		CFStringRef uid = CFStringCreateWithCString(NULL, device, kCFStringEncodingUTF8);

		*error = uid == NULL ? -1
			: AudioQueueSetProperty(input->queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
		if (uid != NULL) {
			CFRelease(uid);
		}
		if (*error != noErr) {
			treble_input_close(input);
			return NULL;
		}
	}

	/* A thirtieth of a second in each. */
	bytes = (UInt32)(sampleRate / 30) * channels * sizeof(short);
	for (index = 0; index < TREBLE_INPUT_BUFFERS; index++) {
		AudioQueueBufferRef buffer;

		*error = AudioQueueAllocateBuffer(input->queue, bytes, &buffer);
		if (*error == noErr) {
			*error = AudioQueueEnqueueBuffer(input->queue, buffer, 0, NULL);
		}
		if (*error != noErr) {
			treble_input_close(input);
			return NULL;
		}
	}

	*error = AudioQueueStart(input->queue, NULL);
	if (*error != noErr) {
		treble_input_close(input);
		return NULL;
	}

	return input;
}

unsigned int treble_input_read(void* handle, short* samples, unsigned int frames)
{
	treble_input* input = handle;
	uint32_t read = input->readIndex;
	uint32_t available = input->writeIndex - read;
	unsigned int index;

	if (frames > available) {
		frames = available;
	}

	for (index = 0; index < frames; index++) {
		uint32_t slot = (read + index) % input->capacityFrames;

		memcpy(samples + (size_t)index * input->channels,
			input->ring + (size_t)slot * input->channels,
			input->channels * sizeof(short));
	}

	input->readIndex = read + frames;

	return frames;
}

/* Whether samples stopped coming, which are never late while there is a device. The
 * queue says that it still runs. */
int treble_input_is_dead(void* handle)
{
	const treble_input* input = handle;
	uint64_t calledAt = input->calledAt;

	return calledAt != 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - calledAt > TREBLE_INPUT_SILENT_NS;
}
#endif
