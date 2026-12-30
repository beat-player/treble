-- Android output through AAudio.
--
-- AAudio is the NDK's native playback API, available from Android 8.0 (API 26).
-- One stream stays open for as long as the player has something to play, and the
-- stream is opened without a data callback, so this side keeps the same push model
-- as the other backends: ask how much fits, write that much, and let AAudio's
-- frame counters answer where playback is.
local ffi = require("ffi")

ffi.cdef([[
	typedef struct AAudioStreamStruct AAudioStream;
	typedef struct AAudioStreamBuilderStruct AAudioStreamBuilder;

	int32_t AAudio_createStreamBuilder(AAudioStreamBuilder **builder);
	int32_t AAudioStreamBuilder_delete(AAudioStreamBuilder *builder);
	void AAudioStreamBuilder_setDeviceId(AAudioStreamBuilder *builder, int32_t deviceId);
	void AAudioStreamBuilder_setDirection(AAudioStreamBuilder *builder, int32_t direction);
	void AAudioStreamBuilder_setSharingMode(AAudioStreamBuilder *builder, int32_t sharingMode);
	void AAudioStreamBuilder_setFormat(AAudioStreamBuilder *builder, int32_t format);
	void AAudioStreamBuilder_setChannelCount(AAudioStreamBuilder *builder, int32_t channelCount);
	void AAudioStreamBuilder_setSampleRate(AAudioStreamBuilder *builder, int32_t sampleRate);
	void AAudioStreamBuilder_setBufferCapacityInFrames(AAudioStreamBuilder *builder, int32_t numFrames);
	void AAudioStreamBuilder_setPerformanceMode(AAudioStreamBuilder *builder, int32_t mode);
	int32_t AAudioStreamBuilder_openStream(AAudioStreamBuilder *builder, AAudioStream **stream);

	int32_t AAudioStream_close(AAudioStream *stream);
	int32_t AAudioStream_requestStart(AAudioStream *stream);
	int32_t AAudioStream_requestPause(AAudioStream *stream);
	int32_t AAudioStream_requestFlush(AAudioStream *stream);
	int32_t AAudioStream_requestStop(AAudioStream *stream);
	int32_t AAudioStream_getState(AAudioStream *stream);
	int32_t AAudioStream_waitForStateChange(
		AAudioStream *stream,
		int32_t inputState,
		int32_t *nextState,
		int64_t timeoutNanoseconds
	);
	int32_t AAudioStream_write(
		AAudioStream *stream,
		const void *buffer,
		int32_t numFrames,
		int64_t timeoutNanoseconds
	);
	int32_t AAudioStream_read(AAudioStream *stream, void *buffer, int32_t numFrames, int64_t timeoutNanoseconds);
	void AAudioStreamBuilder_setInputPreset(AAudioStreamBuilder *builder, int32_t inputPreset);
	int32_t AAudioStream_getBufferCapacityInFrames(AAudioStream *stream);
	int32_t AAudioStream_setBufferSizeInFrames(AAudioStream *stream, int32_t numFrames);
	int32_t AAudioStream_getFramesPerBurst(AAudioStream *stream);
	int64_t AAudioStream_getFramesWritten(AAudioStream *stream);
	int64_t AAudioStream_getFramesRead(AAudioStream *stream);
	int32_t AAudioStream_getSampleRate(AAudioStream *stream);
	int32_t AAudioStream_getChannelCount(AAudioStream *stream);
	int32_t AAudioStream_getXRunCount(AAudioStream *stream);
	const char *AAudio_convertResultToText(int32_t result);

	int usleep(unsigned int microseconds);
]])

--- The subset of the AAudio library this backend calls. A real `ffi.load` namespace
--- satisfies it; tests pass a stand-in to drive the stream state machine without a device.
---@class treble.raw.aaudio.Library
---@field AAudio_createStreamBuilder fun(builder: ffi.cdata*): number
---@field AAudioStreamBuilder_delete fun(builder: ffi.cdata*): number
---@field AAudioStreamBuilder_setDeviceId fun(builder: ffi.cdata*, deviceId: number)
---@field AAudioStreamBuilder_setDirection fun(builder: ffi.cdata*, direction: number)
---@field AAudioStreamBuilder_setSharingMode fun(builder: ffi.cdata*, sharingMode: number)
---@field AAudioStreamBuilder_setFormat fun(builder: ffi.cdata*, format: number)
---@field AAudioStreamBuilder_setChannelCount fun(builder: ffi.cdata*, channelCount: number)
---@field AAudioStreamBuilder_setSampleRate fun(builder: ffi.cdata*, sampleRate: number)
---@field AAudioStreamBuilder_setBufferCapacityInFrames fun(builder: ffi.cdata*, numFrames: number)
---@field AAudioStreamBuilder_setPerformanceMode fun(builder: ffi.cdata*, mode: number)
---@field AAudioStreamBuilder_openStream fun(builder: ffi.cdata*, stream: ffi.cdata*): number
---@field AAudioStream_close fun(stream: ffi.cdata*): number
---@field AAudioStream_requestStart fun(stream: ffi.cdata*): number
---@field AAudioStream_requestPause fun(stream: ffi.cdata*): number
---@field AAudioStream_requestFlush fun(stream: ffi.cdata*): number
---@field AAudioStream_requestStop fun(stream: ffi.cdata*): number
---@field AAudioStream_getState fun(stream: ffi.cdata*): number
---@field AAudioStream_waitForStateChange fun(stream: ffi.cdata*, inputState: number, nextState: ffi.cdata*, timeoutNanoseconds: number): number
---@field AAudioStream_write fun(stream: ffi.cdata*, buffer: ffi.cdata*, numFrames: number, timeoutNanoseconds: number): number
---@field AAudioStream_read fun(stream: ffi.cdata*, buffer: ffi.cdata*, numFrames: number, timeoutNanoseconds: number): number
---@field AAudioStreamBuilder_setInputPreset fun(builder: ffi.cdata*, inputPreset: number)
---@field AAudioStream_getBufferCapacityInFrames fun(stream: ffi.cdata*): number
---@field AAudioStream_setBufferSizeInFrames fun(stream: ffi.cdata*, numFrames: number): number
---@field AAudioStream_getFramesPerBurst fun(stream: ffi.cdata*): number
---@field AAudioStream_getFramesWritten fun(stream: ffi.cdata*): number
---@field AAudioStream_getFramesRead fun(stream: ffi.cdata*): number
---@field AAudioStream_getSampleRate fun(stream: ffi.cdata*): number
---@field AAudioStream_getChannelCount fun(stream: ffi.cdata*): number
---@field AAudioStream_getXRunCount fun(stream: ffi.cdata*): number
---@field AAudio_convertResultToText fun(result: number): ffi.cdata*

-- The versioned soname is what Android ships. A missing library is reported when
-- playback is asked for rather than making the module fail to load, so tag reading
-- and decoding still work on a device without it.
---@type treble.raw.aaudio.Library?
local aaudio = nil

do
	local isLoaded, library = pcall(ffi.load, "aaudio")
	if isLoaded then
		---@cast library treble.raw.aaudio.Library
		aaudio = library
	end
end

---@class treble.raw.aaudio
---@field open fun(sampleRate: number, channels: number, device: string?): treble.OutputStream?, string?
---@field openInput fun(sampleRate: number, channels: number, device: string?, isVoice: boolean?): treble.InputStream?, string?
---@field openInputWith fun(library: treble.raw.aaudio.Library?, sampleRate: number, channels: number, device: string?, isVoice: boolean?): treble.InputStream?, string?
---@field openWith fun(library: treble.raw.aaudio.Library?, sampleRate: number, channels: number, device: string?): treble.raw.aaudio.Stream?, string?
local lib = {}

--- Whether the device has AAudio: Android 8.0 and later do, and nothing else does.
---@return boolean
function lib.available()
	return aaudio ~= nil
end

local DIRECTION_OUTPUT = 0
local DIRECTION_INPUT = 1

-- The one for calls, which takes out what comes from the speaker. Android 9 and later.
local INPUT_PRESET_VOICE_COMMUNICATION = 7

local SHARING_MODE_SHARED = 1

local FORMAT_PCM_I16 = 1

local PERFORMANCE_MODE_POWER_SAVING = 11

local STATE_UNINITIALIZED = 0
local STATE_UNKNOWN = 1
local STATE_OPEN = 2
local STATE_STARTING = 3
local STATE_STARTED = 4
local STATE_PAUSING = 5
local STATE_PAUSED = 6
local STATE_FLUSHING = 7
local STATE_FLUSHED = 8
local STATE_STOPPING = 9
local STATE_STOPPED = 10
local STATE_CLOSING = 11
local STATE_CLOSED = 12
local STATE_DISCONNECTED = 13

local RESULT_OK = 0

-- AAudio result codes (aaudio_result_t, NDK AAudio.h). A disconnected stream is
-- reported as DISCONNECTED, and a closed or dead one as INVALID_HANDLE/NO_SERVICE
-- (or through the CLOSED/DISCONNECTED state), so all of these poison the handle.
local ERROR_INTERNAL = -896
local ERROR_INVALID_HANDLE = -892
local ERROR_UNAVAILABLE = -889
local ERROR_TIMEOUT = -885
local ERROR_WOULD_BLOCK = -884
local ERROR_NO_SERVICE = -881
local ERROR_DISCONNECTED = -899

-- Long enough that a busy frame does not starve the device, short enough that a
-- seek does not leave a long tail of stale audio. Power-saving mode gets a larger
-- buffer than the desktop backends: the app's feeder sleeps between wakes, and one
-- late wake must not empty the device.
local DEVICE_LATENCY_SECONDS = 0.25

-- How long a state change may take before the call gives up. The control calls are
-- asynchronous; waiting for the state they ask for is what keeps flush and pause
-- from returning while the device is still playing.
local STATE_TIMEOUT_NS = 100000000
local STATE_STEPS = 10

local BuilderPointer = ffi.typeof("AAudioStreamBuilder*[1]")
local StreamPointer = ffi.typeof("AAudioStream*[1]")
local StateValue = ffi.typeof("int32_t[1]")

---@class treble.raw.aaudio.Stream: treble.OutputStream
---@field sampleRate number
---@field channels number
---@field private handle treble.ffi.aaudioStream
---@field private library treble.raw.aaudio.Library
---@field private capacity number # Frames the stream can hold
---@field private written number # Frames written in the current timeline
---@field private readBase number # AAudio's read counter when the timeline began
---@field private isStarted boolean # Observed in STATE_STARTED
---@field private isStarting boolean # requestStart accepted, not yet observed STARTED
---@field private isPaused boolean
---@field private broken boolean # The handle cannot be used again
---@field private xruns number # XRun count last seen
---@field private xrunBaseline boolean # Whether the post-start XRun baseline was taken
local Stream = {}
Stream.__index = Stream

---@param result number
---@param library treble.raw.aaudio.Library?
---@return string
local function errorText(result, library)
	local listener = library or aaudio
	local converted = listener ~= nil and listener.AAudio_convertResultToText(result) or nil
	if converted == nil then
		return string.format("unknown error (%d)", result)
	end

	return string.format("%s (%d)", ffi.string(converted), result)
end

---@param result number
---@return boolean
local function isFatalError(result)
	return result == ERROR_DISCONNECTED
		or result == ERROR_INVALID_HANDLE
		or result == ERROR_NO_SERVICE
		or result == ERROR_INTERNAL
		or result == ERROR_UNAVAILABLE
end

---@param state number
---@return boolean
local function isFatalState(state)
	return state == STATE_UNINITIALIZED
		or state == STATE_CLOSING
		or state == STATE_CLOSED
		or state == STATE_DISCONNECTED
end

function Stream:markBroken()
	self.broken = true
	self.isStarted = false
	self.isStarting = false
end

--- Polls the device state and XRun count. AAudio only reports disconnects and
--- underruns through its state and counters when no callback is installed.
function Stream:refresh()
	if self.broken then
		return
	end

	local handle = self.handle
	if handle == nil then
		self:markBroken()
		return
	end

	local library = self.library
	local state = library.AAudioStream_getState(handle)
	if isFatalState(state) then
		self:markBroken()
		return
	end

	if state == STATE_STARTED then
		self.isStarted = true
		self.isStarting = false
		if not self.xrunBaseline then
			self.xrunBaseline = true
			local count = tonumber(library.AAudioStream_getXRunCount(handle))
			if count ~= nil and count >= 0 then
				self.xruns = count
			end
		end
	elseif state == STATE_STARTING then
		self.isStarted = false
		self.isStarting = true
	else
		if self.isStarting then
			-- A requested start that never reached STARTED was refused or dropped.
			self:markBroken()
			return
		end
		if self.isStarted and not self.isPaused then
			-- Playback fell out of STARTED without a pause of ours: underrun or sink loss.
			self:markBroken()
			return
		end
		self.isStarted = false
	end

	if self.isStarted and self.xrunBaseline then
		local count = tonumber(library.AAudioStream_getXRunCount(handle))
		if count ~= nil and count >= 0 then
			if count > self.xruns then
				self.xruns = count
				-- An underrun means frames were lost on the device; reopen to resync.
				self:markBroken()
				return
			end
			self.xruns = count
		end
	end
end

function Stream:isBroken()
	if self.broken or self.handle == nil then
		return true
	end

	self:refresh()

	return self.broken
end

--- Requests playback to start, leaving it in flight until the state is observed as
--- STARTED. A refused or failed start poisons the handle rather than pretending it runs.
---@return boolean ok
function Stream:start()
	if self.handle == nil or self.broken then
		return false
	end

	local library = self.library
	local result = library.AAudioStream_requestStart(self.handle)
	if result ~= RESULT_OK then
		local state = library.AAudioStream_getState(self.handle)
		if state == STATE_STARTED then
			self.isStarted = true
			self.isStarting = false
			return true
		end

		self:markBroken()
		return false
	end

	self.isStarting = true
	self.isStarted = false
	self:refresh()
	return not self.broken
end

--- Waits until the stream reaches `target`, polling through timeouts. A timeout only
--- means the transition is still in flight, not that it failed; `broken` reports a
--- device failure, and the caller gets `false, false` when the budget ran out.
---@param stream treble.raw.aaudio.Stream
---@param target number
---@return boolean reached
---@return boolean broken
local function waitForState(stream, target)
	local handle = stream.handle
	if handle == nil then
		stream:markBroken()
		return false, true
	end

	local library = stream.library
	local value = StateValue()
	local state = library.AAudioStream_getState(handle)

	for _ = 1, STATE_STEPS do
		if state == target then
			return true, false
		end
		if isFatalState(state) then
			stream:markBroken()
			return false, true
		end

		local result = library.AAudioStream_waitForStateChange(handle, state, value, STATE_TIMEOUT_NS)
		state = library.AAudioStream_getState(handle)

		if state == target then
			return true, false
		end
		if isFatalState(state) then
			stream:markBroken()
			return false, true
		end
		if result == ERROR_TIMEOUT then
			-- Not a failure: the state simply has not moved yet, so poll again.
		elseif result < 0 and isFatalError(result) then
			stream:markBroken()
			return false, true
		end
	end

	return false, false
end

--- Frames the device can take right now. A stream that has not started yet can take
--- its whole buffer, which is what lets the first write fill it before playback
--- begins rather than starting on an empty device.
function Stream:avail()
	if self.handle == nil or self.broken then
		return 0
	end

	self:refresh()
	if self.broken then
		return 0
	end

	local read = tonumber(self.library.AAudioStream_getFramesRead(self.handle)) or 0
	if read < 0 then
		read = 0
	end
	local inFlight = self.written - (read - self.readBase)

	if inFlight < 0 then
		inFlight = 0
	end

	local free = self.capacity - inFlight

	return free > 0 and free or 0
end

---@param samples ffi.cdata*
---@param frames number
function Stream:write(samples, frames)
	if self.handle == nil or self.broken then
		return 0
	end

	if frames > self.capacity then
		frames = self.capacity
	end

	if frames <= 0 then
		return 0
	end

	self:refresh()
	if self.broken then
		return 0
	end

	local written = self.library.AAudioStream_write(self.handle, samples, frames, 0)

	if written < 0 then
		if written == ERROR_TIMEOUT or written == ERROR_WOULD_BLOCK then
			return 0
		end

		-- A disconnected/closed/dead stream cannot be revived by requestStart; the
		-- player closes it and opens a fresh one from the last played position. A
		-- write is only issued while the stream should be writable, so any other
		-- error (including INVALID_STATE) also means the handle changed underneath.
		self:markBroken()
		return 0
	end

	self.written = self.written + written

	-- Output streams must have data queued before they start, or they underflow.
	-- Starting on the first successful write is what fills that buffer first.
	if not self.isStarted and not self.isStarting and not self.isPaused then
		self:start()
	end

	return written
end

--- Frames written but not heard yet, which is the playback position's clock.
function Stream:delay()
	if self.handle == nil then
		return 0
	end

	if not self.broken then
		self:refresh()
	end

	local read = tonumber(self.library.AAudioStream_getFramesRead(self.handle)) or 0
	if read < 0 then
		read = 0
	end
	local inFlight = self.written - (read - self.readBase)

	return inFlight > 0 and inFlight or 0
end

--- Plays out what the device holds and then leaves it idle. This is what keeps the
--- tail of a short track from being dropped when nothing follows it.
function Stream:drain()
	local waited = 0

	while not self.broken and self:delay() > 0 and waited < 1000 do
		ffi.C.usleep(5000)
		waited = waited + 5
	end
end

---@param isPaused boolean
function Stream:setPaused(isPaused)
	self.isPaused = isPaused
	if self.handle == nil or self.broken then
		return
	end

	self:refresh()
	if self.broken then
		return
	end

	local library = self.library

	if isPaused then
		local state = library.AAudioStream_getState(self.handle)
		if self.isStarted or self.isStarting then
			self.isStarted = false
			self.isStarting = false
			if state == STATE_STARTED or state == STATE_STARTING then
				local result = library.AAudioStream_requestPause(self.handle)
				if result ~= RESULT_OK then
					local after = library.AAudioStream_getState(self.handle)
					if isFatalError(result) or isFatalState(after) then
						self:markBroken()
						return
					end
					if after ~= STATE_PAUSED and after ~= STATE_PAUSING
						and after ~= STATE_STOPPED and after ~= STATE_STOPPING then
						self:markBroken()
						return
					end
				end
				waitForState(self, STATE_PAUSED)
			end
		elseif state == STATE_PAUSING then
			waitForState(self, STATE_PAUSED)
		end

		return
	end

	if self.isStarted or self.isStarting then
		return
	end

	local state = library.AAudioStream_getState(self.handle)
	if state == STATE_STARTED then
		self.isStarted = true
		self.isStarting = false
		return
	end
	if state == STATE_STARTING then
		self.isStarting = true
		self.isStarted = false
		return
	end
	if state ~= STATE_PAUSED and state ~= STATE_OPEN and state ~= STATE_STOPPED and state ~= STATE_FLUSHED then
		return
	end

	-- Resuming must not start an empty buffer: only start when frames are already
	-- queued, otherwise the next write primes the device and starts it.
	if self:delay() > 0 then
		self:start()
	end
end

--- Throws away what the device still holds, which is what a seek needs. AAudio only
--- flushes a paused stream, so a running one is paused first. Playback is not started
--- again here: the next write primes the buffer and starts it.
---@return boolean ok
function Stream:flush()
	if self.handle == nil or self.broken then
		return false
	end

	self:refresh()
	if self.broken then
		return false
	end

	local library = self.library
	local wasStarted = self.isStarted or self.isStarting
	local state = library.AAudioStream_getState(self.handle)

	self.isStarted = false
	self.isStarting = false

	if wasStarted then
		if state == STATE_STARTED or state == STATE_STARTING then
			local result = library.AAudioStream_requestPause(self.handle)
			if result ~= RESULT_OK then
				local after = library.AAudioStream_getState(self.handle)
				if isFatalError(result) or isFatalState(after) then
					self:markBroken()
					return false
				end
			end
		end

		local reached, broken = waitForState(self, STATE_PAUSED)
		if broken then
			return false
		end
		if not reached then
			-- Still pausing after the wait budget: report the timeout rather than
			-- pretending the device was flushed.
			return false
		end
		state = library.AAudioStream_getState(self.handle)
	end

	if state == STATE_PAUSING or state == STATE_STOPPING then
		local target = state == STATE_PAUSING and STATE_PAUSED or STATE_STOPPED
		local reached, broken = waitForState(self, target)
		if broken then
			return false
		end
		if not reached then
			return false
		end
		state = library.AAudioStream_getState(self.handle)
	end

	if state == STATE_FLUSHING then
		local reached, broken = waitForState(self, STATE_FLUSHED)
		if broken then
			return false
		end
		if not reached then
			return false
		end
	else
		local result = library.AAudioStream_requestFlush(self.handle)
		if result ~= RESULT_OK then
			local after = library.AAudioStream_getState(self.handle)
			if isFatalError(result) or isFatalState(after) then
				self:markBroken()
			end
			return false
		end

		local reached, broken = waitForState(self, STATE_FLUSHED)
		if broken then
			return false
		end
		if not reached then
			return false
		end
	end

	-- The frame counters are not reset by a flush: they may advance past the dropped
	-- frames. Taking the read counter after the flush makes what is left the new zero.
	local read = tonumber(library.AAudioStream_getFramesRead(self.handle))
	if read == nil or read < 0 then
		read = 0
	end
	self.readBase = read
	self.written = 0

	return true
end

function Stream:close()
	if self.handle ~= nil then
		self.library.AAudioStream_close(self.handle)
		self.handle = nil
	end
	self.broken = true
	self.isStarted = false
	self.isStarting = false
end

--- Opens through an explicit AAudio library. The public `open` uses the loaded one;
--- tests pass a stand-in to exercise the state machine without a device.
---@param library treble.raw.aaudio.Library?
---@param sampleRate number
---@param channels number
---@param device string? # An AAudio device id as text, or the default output
---@return treble.raw.aaudio.Stream? stream
---@return string? err
function lib.openWith(library, sampleRate, channels, device)
	if library == nil then
		return nil, "AAudio is not available on this device (Android 8.0 or newer is required)"
	end

	local builders = BuilderPointer()
	local result = library.AAudio_createStreamBuilder(builders)
	if result ~= RESULT_OK then
		return nil, "Failed to create the AAudio stream builder: " .. errorText(result, library)
	end

	local builder = builders[0]

	library.AAudioStreamBuilder_setDirection(builder, DIRECTION_OUTPUT)
	library.AAudioStreamBuilder_setSharingMode(builder, SHARING_MODE_SHARED)
	library.AAudioStreamBuilder_setFormat(builder, FORMAT_PCM_I16)
	library.AAudioStreamBuilder_setChannelCount(builder, channels)
	library.AAudioStreamBuilder_setSampleRate(builder, sampleRate)
	library.AAudioStreamBuilder_setPerformanceMode(builder, PERFORMANCE_MODE_POWER_SAVING)

	local capacity = math.max(256, math.floor(sampleRate * DEVICE_LATENCY_SECONDS))
	library.AAudioStreamBuilder_setBufferCapacityInFrames(builder, capacity)

	local deviceId = tonumber(device)
	if deviceId ~= nil then
		library.AAudioStreamBuilder_setDeviceId(builder, deviceId)
	end

	local streams = StreamPointer()
	result = library.AAudioStreamBuilder_openStream(builder, streams)
	local deleteResult = library.AAudioStreamBuilder_delete(builder)

	if result ~= RESULT_OK then
		return nil, "Failed to open the AAudio stream: " .. errorText(result, library)
	end
	if deleteResult ~= RESULT_OK then
		library.AAudioStream_close(streams[0])
		return nil, "Failed to delete the AAudio stream builder: " .. errorText(deleteResult, library)
	end

	local handle = streams[0]

	-- A device may round the buffer to its own burst size; use what was allocated.
	local actualCapacity = library.AAudioStream_getBufferCapacityInFrames(handle)
	if actualCapacity > 0 then
		capacity = actualCapacity
	end
	-- The capacity is only what the buffer may grow to; the part that is used starts out at a few
	-- bursts, which a writer has to top up every few milliseconds. Using all of it lets a writer
	-- sleep for a good part of DEVICE_LATENCY_SECONDS between writes, which is what a phone
	-- playing in the background wants.
	local sized = library.AAudioStream_setBufferSizeInFrames(handle, capacity)
	if sized < 0 then
		-- Buffer tuning is advisory; keep the opened stream with its default size.
		sized = 0
	end
	if sized > 0 then
		capacity = sized
	end

	local read = tonumber(library.AAudioStream_getFramesRead(handle))
	if read == nil or read < 0 then
		read = 0
	end

	---@type treble.raw.aaudio.Stream
	local stream = setmetatable({
		handle = handle,
		library = library,
		sampleRate = sampleRate,
		channels = channels,
		capacity = capacity,
		written = 0,
		readBase = read,
		isStarted = false,
		isStarting = false,
		isPaused = false,
		broken = false,
		xruns = 0,
		xrunBaseline = false,
	}, Stream)

	return stream
end

--- How late a recorder may read without losing anything.
local INPUT_LATENCY_SECONDS = 0.4

---@class treble.raw.aaudio.Input: treble.InputStream
---@field private handle ffi.cdata*?
---@field private library treble.raw.aaudio.Library
---@field private broken boolean
local Input = {}
Input.__index = Input

---@param samples ffi.cdata*
---@param frames number
---@return number frames
function Input:read(samples, frames)
	if self.broken or self.handle == nil then return 0 end
	local count = self.library.AAudioStream_read(self.handle, samples, frames, 0)
	if count >= 0 then return count end
	if count ~= ERROR_TIMEOUT and count ~= ERROR_WOULD_BLOCK then self.broken = true end
	return 0
end

function Input:isBroken()
	if self.handle == nil then return true end
	if not self.broken then self.broken = isFatalState(self.library.AAudioStream_getState(self.handle)) end
	return self.broken
end

function Input:close()
	if self.handle ~= nil then self.library.AAudioStream_close(self.handle) end
	self.handle = nil
end

--- The app needs the permission `android.permission.RECORD_AUDIO`, in its manifest and from the user.
---@param library treble.raw.aaudio.Library?
---@param sampleRate number
---@param channels number
---@param device string? # An AAudio device id as text, or the default input
---@param isVoice boolean?
---@return treble.raw.aaudio.Input? stream
---@return string? err
function lib.openInputWith(library, sampleRate, channels, device, isVoice)
	if library == nil then return nil, "AAudio is not available on this device (Android 8.0 or newer is required)" end

	local builders = BuilderPointer()
	local result = library.AAudio_createStreamBuilder(builders)
	if result ~= RESULT_OK then return nil, "Failed to create the AAudio stream builder: " .. errorText(result, library) end
	local builder = builders[0]
	library.AAudioStreamBuilder_setDirection(builder, DIRECTION_INPUT)
	library.AAudioStreamBuilder_setSharingMode(builder, SHARING_MODE_SHARED)
	library.AAudioStreamBuilder_setFormat(builder, FORMAT_PCM_I16)
	library.AAudioStreamBuilder_setChannelCount(builder, channels)
	library.AAudioStreamBuilder_setSampleRate(builder, sampleRate)
	library.AAudioStreamBuilder_setBufferCapacityInFrames(builder, math.floor(sampleRate * INPUT_LATENCY_SECONDS))
	-- Android 8 does not have this function.
	if isVoice then pcall(|| -> library.AAudioStreamBuilder_setInputPreset(builder, INPUT_PRESET_VOICE_COMMUNICATION)) end
	local deviceId = tonumber(device)
	if deviceId ~= nil then library.AAudioStreamBuilder_setDeviceId(builder, deviceId) end

	local streams = StreamPointer()
	result = library.AAudioStreamBuilder_openStream(builder, streams)
	library.AAudioStreamBuilder_delete(builder)
	if result ~= RESULT_OK then return nil, "Failed to open the microphone: " .. errorText(result, library) end

	local handle = streams[0]
	local rate, count = library.AAudioStream_getSampleRate(handle), library.AAudioStream_getChannelCount(handle)
	if rate ~= sampleRate or count ~= channels then
		library.AAudioStream_close(handle)
		return nil, string.format("The microphone only records %d channels at %d Hz", count, rate)
	end
	result = library.AAudioStream_requestStart(handle)
	if result ~= RESULT_OK then
		library.AAudioStream_close(handle)
		return nil, "Failed to start recording: " .. errorText(result, library)
	end
	return setmetatable({ handle = handle, library = library, sampleRate = sampleRate, channels = channels, broken = false }, Input)
end

---@param sampleRate number
---@param channels number
---@param device string? # An AAudio device id as text, or the default input
---@param isVoice boolean?
---@return treble.InputStream? stream
---@return string? err
function lib.openInput(sampleRate, channels, device, isVoice)
	return lib.openInputWith(aaudio, sampleRate, channels, device, isVoice)
end

---@param sampleRate number
---@param channels number
---@param device string? # An AAudio device id as text, or the default output
---@return treble.raw.aaudio.Stream? stream
---@return string? err
function lib.open(sampleRate, channels, device)
	return lib.openWith(aaudio, sampleRate, channels, device)
end

return lib
