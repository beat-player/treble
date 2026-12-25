-- Output for the web, through the audio streams of lunajit's web host.
--
-- The browser times what it was given, so a stream plays on while Lua is busy. It
-- keeps all sound back until the user has clicked or pressed a key: until then a
-- stream fills up, reports its delay and does not move, and nothing is lost.
local ffi = require("ffi")
-- Declares the functions of the host.
require("web")

local C = ffi.C

---@class treble.raw.web
---@field open fun(sampleRate: number, channels: number, device: string?): treble.OutputStream?, string?
local web = {}

---@class treble.raw.web.Stream: treble.OutputStream
---@field sampleRate number
---@field channels number
---@field private id number
local Stream = {}
Stream.__index = Stream

--- Frames to write now so that the stream does not run out before the next frame.
function Stream:avail()
	return C.web_audio_avail(self.id)
end

--- Takes everything, also more than `avail` says: `treble.play` hands over a whole
--- sound at once, and cannot wait for the browser, which plays only in between.
---@param samples ffi.cdata*
---@param frames number
function Stream:write(samples, frames)
	C.web_audio_write(self.id, samples, frames)
	return frames
end

function Stream:delay()
	return C.web_audio_delay(self.id)
end

---@param isPaused boolean
function Stream:setPaused(isPaused)
	C.web_audio_pause(self.id, isPaused and 1 or 0)
end

--- What was written plays out by itself, and waiting for it would stop the page.
function Stream:drain() end

function Stream:flush()
	C.web_audio_flush(self.id)
end

function Stream:close()
	C.web_audio_close(self.id)
end

--- Whether this host has audio streams, which the first ones did not.
---@return boolean
local function isSupported()
	return (pcall(function() return C.web_audio_open end))
end

---@param sampleRate number
---@param channels number
---@param _device string? # The browser picks the device
---@return treble.raw.web.Stream? stream
---@return string? err
function web.open(sampleRate, channels, _device)
	if not isSupported() then
		return nil, "This app was built with an old lunajit, which has no audio on the web. "
			.. "Delete luajit/libluajit-web-wasm32 in the directory of lde and build it again"
	end

	local id = C.web_audio_open(sampleRate, channels)
	if id == 0 then
		return nil, "The browser has no audio output for " .. sampleRate .. " Hz and " .. channels .. " channels"
	end

	return setmetatable({ id = id, sampleRate = sampleRate, channels = channels }, Stream)
end

return web
