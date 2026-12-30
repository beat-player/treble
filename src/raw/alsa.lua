-- ALSA output for the player, and input for the recorder.
--
-- One stream stays open for as long as the player has something to play, and the
-- player only ever writes what snd_pcm_avail_update reports as writable, so the
-- caller never blocks.
local ffi = require("ffi")

ffi.cdef([[
	typedef void snd_pcm_t;
	typedef long snd_pcm_sframes_t;

	int snd_pcm_open(snd_pcm_t **pcm, const char *name, int stream, int mode);
	int snd_pcm_close(snd_pcm_t *pcm);
	int snd_pcm_set_params(
		snd_pcm_t *pcm,
		int format,
		int access,
		unsigned int channels,
		unsigned int rate,
		int soft_resample,
		unsigned int latency
	);
	snd_pcm_sframes_t snd_pcm_writei(snd_pcm_t *pcm, const void *buffer, unsigned int size);
	snd_pcm_sframes_t snd_pcm_avail_update(snd_pcm_t *pcm);
	int snd_pcm_delay(snd_pcm_t *pcm, snd_pcm_sframes_t *delayp);
	int snd_pcm_pause(snd_pcm_t *pcm, int enable);
	int snd_pcm_drop(snd_pcm_t *pcm);
	int snd_pcm_drain(snd_pcm_t *pcm);
	int snd_pcm_prepare(snd_pcm_t *pcm);
	int snd_pcm_start(snd_pcm_t *pcm);
	snd_pcm_sframes_t snd_pcm_readi(snd_pcm_t *pcm, void *buffer, unsigned long size);
	int snd_pcm_state(snd_pcm_t *pcm);
	const char *snd_strerror(int errnum);
]])

---@class treble.ffi.pcm: ffi.cdata*

-- The versioned name is what the runtime ships; the unversioned "asound" only
-- exists when the development package is installed.
--
-- Android has no libasound whatsoever, so a missing library is reported when
-- playback is asked for rather than making the module fail to load: every other
-- part of the library still works there.
---@type ffi.namespace*?
local asound = nil

do
	local isLoaded, library = pcall(ffi.load, "asound.so.2")
	if isLoaded then
		asound = library
	end
end

---@class treble.raw.alsa
---@field open fun(sampleRate: number, channels: number, device: string?): treble.OutputStream?, string?
---@field openInput fun(sampleRate: number, channels: number, device: string?): treble.InputStream?, string?
local alsa = {}

local DEVICE = "default"

local SND_PCM_STREAM_PLAYBACK = 0
local SND_PCM_STREAM_CAPTURE = 1
local SND_PCM_BLOCKING = 0
local SND_PCM_NONBLOCK = 1
local SND_PCM_FORMAT_S16_LE = 2
local SND_PCM_ACCESS_RW_INTERLEAVED = 3
local SOFT_RESAMPLE = 1

local SND_PCM_STATE_RUNNING = 3
local SND_PCM_STATE_DRAINING = 5
local SND_PCM_STATE_PAUSED = 6

-- Long enough that a busy frame does not starve the device, short enough that a
-- seek does not have a quarter second of stale audio to throw away.
local DEVICE_LATENCY_US = 150000

-- How late a recorder may read without losing anything.
local INPUT_LATENCY_US = 400000

-- Nothing was recorded yet, and too much was: the reader came too late, or the system slept.
local EAGAIN = -11
local EPIPE = -32
local ESTRPIPE = -86

local PcmHandle = ffi.typeof("snd_pcm_t*[1]")
local DelayPointer = ffi.typeof("snd_pcm_sframes_t[1]")

---@class treble.raw.alsa.Stream: treble.OutputStream
---@field sampleRate number
---@field channels number
---@field private pcm treble.ffi.pcm
---@field private library ffi.namespace*
local Stream = {}
Stream.__index = Stream

--- Frames the device can take right now. An underrun leaves the stream in a
--- state that takes no writes, so it is prepared again here.
function Stream:avail()
	local frames = self.library.snd_pcm_avail_update(self.pcm)
	if frames < 0 then
		self.library.snd_pcm_prepare(self.pcm)
		frames = self.library.snd_pcm_avail_update(self.pcm)
	end

	return frames > 0 and tonumber(frames) or 0
end

---@param samples ffi.cdata*
---@param frames number
function Stream:write(samples, frames)
	local written = self.library.snd_pcm_writei(self.pcm, samples, frames)

	if written < 0 then
		-- An underrun (EPIPE) or a suspended device must not end playback: put the
		-- stream back in a writable state and try the same frames again.
		if self.library.snd_pcm_prepare(self.pcm) < 0 then
			return 0
		end

		written = self.library.snd_pcm_writei(self.pcm, samples, frames)
		if written < 0 then
			return 0
		end
	end

	return tonumber(written)
end

--- Frames handed to the device that have not been heard yet, which is what turns
--- written frames into a playback position.
---
--- A stream that is not running has nothing left to play, but the plugin can keep
--- reporting frames it never played: after an underrun it says the buffer is still
--- partly queued while the state sits at PREPARED. Only a running or draining
--- stream can be trusted to answer. A paused stream still holds what it had queued,
--- which is the position suspend() resumes from.
function Stream:delay()
	local state = self.library.snd_pcm_state(self.pcm)
	if state ~= SND_PCM_STATE_RUNNING and state ~= SND_PCM_STATE_DRAINING and state ~= SND_PCM_STATE_PAUSED then
		return 0
	end

	local delay = DelayPointer()
	if self.library.snd_pcm_delay(self.pcm, delay) < 0 then
		return 0
	end

	return delay[0] > 0 and tonumber(delay[0]) or 0
end

--- Plays out what the device holds and then leaves it idle. This is what keeps the
--- tail of a short track from being dropped when nothing follows it.
function Stream:drain()
	self.library.snd_pcm_drain(self.pcm)
end

---@param isPaused boolean
function Stream:setPaused(isPaused)
	self.library.snd_pcm_pause(self.pcm, isPaused and 1 or 0)
end

--- Throws away what the device still holds, which is what a seek needs.
function Stream:flush()
	self.library.snd_pcm_drop(self.pcm)
	self.library.snd_pcm_prepare(self.pcm)
end

function Stream:close()
	if self.pcm ~= nil then
		self.library.snd_pcm_close(self.pcm)
		self.pcm = nil
	end
end

---@class treble.raw.alsa.Input: treble.InputStream
---@field sampleRate number
---@field channels number
---@field private pcm treble.ffi.pcm?
---@field private library ffi.namespace*
---@field private broken boolean
local Input = {}
Input.__index = Input

---@param samples ffi.cdata*
---@param frames number
function Input:read(samples, frames)
	local pcm = self.pcm
	if pcm == nil or self.broken then
		return 0
	end

	local count = tonumber(self.library.snd_pcm_readi(pcm, samples, frames)) --[[@as number]]
	if count >= 0 then
		return count
	end

	if count == EPIPE or count == ESTRPIPE then
		-- What was recorded is lost, and it only goes on after a new start.
		self.broken = self.library.snd_pcm_prepare(pcm) < 0 or self.library.snd_pcm_start(pcm) < 0
	elseif count ~= EAGAIN then
		self.broken = true
	end

	return 0
end

function Input:isBroken()
	return self.broken
end

function Input:close()
	if self.pcm ~= nil then
		self.library.snd_pcm_close(self.pcm)
		self.pcm = nil
	end
	self.broken = true
end

--- Opens a device in the format the caller wants. ALSA converts it, if it has to.
---@param direction number
---@param mode number
---@param latency number # In microseconds
---@param sampleRate number
---@param channels number
---@param device string?
---@return treble.ffi.pcm? pcm
---@return string|ffi.namespace* errOrLibrary
local function openPcm(direction, mode, latency, sampleRate, channels, device)
	local lib = asound
	if lib == nil then
		return nil, "ALSA is not available on this system"
	end

	local handle = PcmHandle()
	local err = lib.snd_pcm_open(handle, device or DEVICE, direction, mode)
	if err < 0 then
		return nil, "Failed to open the PCM device: " .. ffi.string(lib.snd_strerror(err))
	end

	---@type treble.ffi.pcm
	local pcm = handle[0]

	-- Soft resampling lets one device follow whatever rate a track uses.
	err = lib.snd_pcm_set_params(
		pcm,
		SND_PCM_FORMAT_S16_LE,
		SND_PCM_ACCESS_RW_INTERLEAVED,
		channels,
		sampleRate,
		SOFT_RESAMPLE,
		latency
	)
	if err < 0 then
		lib.snd_pcm_close(pcm)
		return nil, "Failed to set the PCM parameters: " .. ffi.string(lib.snd_strerror(err))
	end

	return pcm, lib
end

---@param sampleRate number
---@param channels number
---@param device string? # An ALSA device name, such as "hw:1,0", or the default
---@return treble.raw.alsa.Stream? stream
---@return string? err
function alsa.open(sampleRate, channels, device)
	local pcm, lib = openPcm(SND_PCM_STREAM_PLAYBACK, SND_PCM_BLOCKING, DEVICE_LATENCY_US, sampleRate, channels, device)
	if pcm == nil then
		return nil, lib --[[@as string]]
	end

	return setmetatable({ pcm = pcm, library = lib, sampleRate = sampleRate, channels = channels }, Stream)
end

---@param sampleRate number
---@param channels number
---@param device string? # An ALSA device name, such as "hw:1,0", or the default
---@return treble.raw.alsa.Input? stream
---@return string? err
function alsa.openInput(sampleRate, channels, device)
	local pcm, lib = openPcm(SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK, INPUT_LATENCY_US, sampleRate, channels, device)
	if pcm == nil then
		return nil, lib --[[@as string]]
	end
	---@cast lib ffi.namespace*

	local err = lib.snd_pcm_start(pcm)
	if err < 0 then
		lib.snd_pcm_close(pcm)
		return nil, "Failed to start recording: " .. ffi.string(lib.snd_strerror(err))
	end

	return setmetatable({
		pcm = pcm, library = lib, sampleRate = sampleRate, channels = channels, broken = false,
	}, Input)
end

return alsa
