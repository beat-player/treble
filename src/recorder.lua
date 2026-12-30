-- Records from a microphone. Nothing here blocks: a program asks from time to time for what has come. The system keeps
-- a few hundred milliseconds for it, and what is older is lost.
local ffi = require("ffi")
local backend = require("treble.output")

local Samples = ffi.typeof("int16_t[?]")

---@class treble.RecordOptions
---@field sampleRate number? # 48000 by default. The system converts, if the device has another one.
---@field channels number? # 1 by default
---@field device string? # What the system calls the device, or the default one
---@field isVoice boolean? # Somebody talks to the program: phones and browsers then take out what the program plays itself

---@class treble.Recorder
---@field sampleRate number
---@field channels number
---@field private stream treble.InputStream
---@field private samples ffi.cdata*
---@field private capacity number
local Recorder = {}
Recorder.__index = Recorder

--- Starts to record.
---@param options treble.RecordOptions?
---@return treble.Recorder? recorder
---@return string? err
function Recorder.new(options)
	local sampleRate, channels = options?.sampleRate or 48000, options?.channels or 1
	if backend.openInput == nil then
		return nil, "Recording is not supported on this system yet"
	end

	local stream, err = backend.openInput(sampleRate, channels, options?.device, options?.isVoice)
	if stream == nil then
		return nil, err
	end

	local capacity = math.ceil(sampleRate / 10)
	return setmetatable({
		stream = stream, sampleRate = sampleRate, channels = channels, capacity = capacity, samples = Samples(capacity * channels),
	}, Recorder)
end

--- What has been recorded since the last time, but no more than a tenth of a second: call it until there are no more
--- frames. The samples of all channels are interleaved, and only stay until the next call.
---@return ffi.cdata* samples # int16_t*
---@return number frames # 0 if nothing has come yet
function Recorder:read()
	return self.samples, self.stream:read(self.samples, self.capacity)
end

--- Whether nothing more will come, as the device was unplugged for example.
---@return boolean
function Recorder:isBroken()
	return self.stream:isBroken()
end

function Recorder:close()
	self.stream:close()
end

return Recorder
