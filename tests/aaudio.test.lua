local test = require("lde-test")
local ffi = require("ffi")
local Player = require("treble.player")
local loaded, backend = pcall(require, "treble.raw.aaudio")
assert(loaded)
---@type treble.raw.aaudio
local AAudio = backend

local STATE_OPEN = 2
local STATE_STARTING = 3
local STATE_STARTED = 4
local STATE_PAUSING = 5
local STATE_PAUSED = 6
local STATE_FLUSHED = 8
local STATE_DISCONNECTED = 13

local ERROR_DISCONNECTED = -899
local ERROR_TIMEOUT = -885

---@class tests.FakeAAudioState
---@field currentState number
---@field startState number
---@field startResult number
---@field writeResult number
---@field pauseResult number
---@field pauseState number
---@field flushResult number
---@field waitTimeouts number
---@field waitError number
---@field afterWait (fun(state: tests.FakeAAudioState, inputState: number))?
---@field capacity number
---@field read number
---@field xruns number
---@field starts number
---@field pauses number
---@field flushes number
---@field waitCalls number
---@field closed number
---@field opens number
---@field writeCalls number
---@field lastWriteFirst number

---@return treble.raw.aaudio.Library library
---@return tests.FakeAAudioState state
local function fakeLibrary()
	---@type tests.FakeAAudioState
	local state = {
		currentState = STATE_OPEN,
		startState = STATE_STARTED,
		startResult = 0,
		writeResult = 0,
		pauseResult = 0,
		pauseState = STATE_PAUSED,
		flushResult = 0,
		waitTimeouts = 0,
		waitError = 0,
		afterWait = nil,
		capacity = 2000,
		read = 0,
		xruns = 0,
		starts = 0,
		pauses = 0,
		flushes = 0,
		waitCalls = 0,
		closed = 0,
		opens = 0,
		writeCalls = 0,
		lastWriteFirst = 0,
	}

	---@type treble.raw.aaudio.Library
	local library = {
		AAudio_createStreamBuilder = function(_)
			return 0
		end,
		AAudioStreamBuilder_delete = function(_)
			return 0
		end,
		AAudioStreamBuilder_setDeviceId = function(_, _) end,
		AAudioStreamBuilder_setDirection = function(_, _) end,
		AAudioStreamBuilder_setSharingMode = function(_, _) end,
		AAudioStreamBuilder_setFormat = function(_, _) end,
		AAudioStreamBuilder_setChannelCount = function(_, _) end,
		AAudioStreamBuilder_setSampleRate = function(_, _) end,
		AAudioStreamBuilder_setBufferCapacityInFrames = function(_, _) end,
		AAudioStreamBuilder_setPerformanceMode = function(_, _) end,
		AAudioStreamBuilder_openStream = function(_, streams)
			state.opens = state.opens + 1
			state.currentState = STATE_OPEN
			streams[0] = ffi.cast("AAudioStream*", 1)
			return 0
		end,
		AAudioStream_close = function(_)
			state.closed = state.closed + 1
			return 0
		end,
		AAudioStream_requestStart = function(_)
			state.starts = state.starts + 1
			if state.startResult ~= 0 then
				return state.startResult
			end
			state.currentState = state.startState
			return 0
		end,
		AAudioStream_requestPause = function(_)
			state.pauses = state.pauses + 1
			if state.pauseResult ~= 0 then
				return state.pauseResult
			end
			state.currentState = state.pauseState
			return 0
		end,
		AAudioStream_requestFlush = function(_)
			state.flushes = state.flushes + 1
			if state.flushResult ~= 0 then
				return state.flushResult
			end
			state.currentState = STATE_FLUSHED
			return 0
		end,
		AAudioStream_requestStop = function(_)
			return 0
		end,
		AAudioStream_getState = function(_)
			return state.currentState
		end,
		AAudioStream_waitForStateChange = function(_, inputState, _, _)
			state.waitCalls = state.waitCalls + 1
			if state.waitError ~= 0 then
				return state.waitError
			end
			if state.waitTimeouts > 0 then
				state.waitTimeouts = state.waitTimeouts - 1
				return ERROR_TIMEOUT
			end
			if state.afterWait ~= nil then
				state.afterWait(state, inputState)
			end
			return 0
		end,
		AAudioStream_write = function(_, buffer, numFrames, _)
			if state.writeResult ~= 0 then
				local result = state.writeResult
				state.writeResult = 0
				return result
			end
			if numFrames > 0 then
				state.writeCalls = state.writeCalls + 1
				state.lastWriteFirst = tonumber(buffer[0]) or 0
			end
			return numFrames
		end,
		AAudioStream_getBufferCapacityInFrames = function(_)
			return state.capacity
		end,
		AAudioStream_setBufferSizeInFrames = function(_, numFrames)
			return numFrames
		end,
		AAudioStream_getFramesPerBurst = function(_)
			return 256
		end,
		AAudioStream_getFramesWritten = function(_)
			return 0
		end,
		AAudioStream_getFramesRead = function(_)
			return state.read
		end,
		AAudioStream_getSampleRate = function(_)
			return 8000
		end,
		AAudioStream_getChannelCount = function(_)
			return 1
		end,
		AAudioStream_getXRunCount = function(_)
			return state.xruns
		end,
		AAudio_convertResultToText = function(_)
			return ffi.cast("const char*", "error")
		end,
	}

	return library, state
end

---@param library treble.raw.aaudio.Library
---@return treble.raw.aaudio.Stream
local function open(library)
	local stream = assert(AAudio.openWith(library, 8000, 1, nil))

	return stream
end

local samples = ffi.new("int16_t[?]", 4096)

---@class tests.RampSource: treble.Source
---@field readPos number
local RampSource = {}
RampSource.__index = RampSource

---@param self tests.RampSource
---@param out ffi.cdata*
---@param frames number
---@return number
function RampSource:read(out, frames)
	local got = math.min(frames, self.frameCount - self.readPos)
	for at = 0, got - 1 do
		out[at] = (self.readPos + at) % 32768
	end
	self.readPos = self.readPos + got
	return got
end

---@param self tests.RampSource
---@param frame number
---@return boolean
function RampSource:seek(frame)
	self.readPos = frame
	return true
end

function RampSource:close() end

---@param frames number
---@return treble.Source
local function rampSource(frames)
	---@type tests.RampSource
	local source = setmetatable({
		channels = 1,
		sampleRate = 8000,
		frameCount = frames,
		tags = nil,
		readPos = 0,
	}, RampSource)

	return source
end

test.it("marks the stream broken when a write returns DISCONNECTED", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	state.writeResult = ERROR_DISCONNECTED
	test.equal(stream:write(samples, 100), 0, "the failed write accepted nothing")
	test.equal(stream:isBroken(), true, "the handle is broken")
	test.equal(state.starts, 0, "no start was attempted on it")
end)

test.it("marks the stream broken when start is refused", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	state.startResult = ERROR_DISCONNECTED
	test.equal(stream:write(samples, 100), 100, "the frames were buffered before start")
	test.equal(stream:isBroken(), true, "the refused start broke the handle")
	test.equal(state.starts, 1)

	test.equal(stream:write(samples, 100), 0, "a broken handle takes no more writes")
	test.equal(state.starts, 1, "and is not started again")
end)

test.it("treats a start as in flight until the state reaches STARTED", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	state.startState = STATE_STARTING
	test.equal(stream:write(samples, 100), 100)
	test.equal(state.starts, 1, "the write primed the buffer and requested start")
	test.equal(stream:isBroken(), false, "STARTING is not a failure")

	test.equal(stream:write(samples, 100), 100)
	test.equal(state.starts, 1, "a write while starting does not request start again")

	state.currentState = STATE_STARTED
	test.equal(stream:isBroken(), false)
	test.equal(stream:write(samples, 100), 100)
	test.equal(state.starts, 1, "once started it stays started")
end)

test.it("does not start a resumed stream before frames are queued", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	test.equal(stream:write(samples, 100), 100)
	stream:setPaused(true)
	test.equal(state.pauses, 1)

	-- The device heard everything before the pause, so the buffer is empty.
	state.read = 100
	local startsBefore = state.starts
	stream:setPaused(false)
	test.equal(state.starts, startsBefore, "resuming an empty stream does not start it")

	test.equal(stream:write(samples, 100), 100, "the first write primes it")
	test.equal(state.starts, startsBefore + 1, "and starts it once primed")
end)

test.it("starts a resumed stream that still holds frames", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	test.equal(stream:write(samples, 100), 100)
	stream:setPaused(true)
	test.equal(state.read, 0, "the device still holds the queued frames")

	local startsBefore = state.starts
	stream:setPaused(false)
	test.equal(state.starts, startsBefore + 1, "resuming non-empty data starts playback")
end)

test.it("polls through wait timeouts instead of treating them as failures", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	test.equal(stream:write(samples, 100), 100)
	state.currentState = STATE_STARTED

	state.pauseState = STATE_PAUSING
	state.waitTimeouts = 2
	state.afterWait = function(fake)
		if fake.currentState == STATE_PAUSING then
			fake.currentState = STATE_PAUSED
		end
	end

	test.equal(stream:flush(), true, "the flush completed after polling through timeouts")
	test.equal(state.flushes, 1, "the flush was requested")
	test.equal(stream:isBroken(), false, "a timeout did not break the stream")
	test.truthy(state.waitCalls >= 3, "the wait was polled again")
end)

test.it("marks the stream broken when a state wait reports DISCONNECTED", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	test.equal(stream:write(samples, 100), 100)
	state.currentState = STATE_STARTED
	state.pauseState = STATE_PAUSING
	state.waitError = ERROR_DISCONNECTED

	stream:setPaused(true)
	test.equal(stream:isBroken(), true)
end)

test.it("marks the stream broken when the device state disconnects", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	test.equal(stream:write(samples, 100), 100)
	state.currentState = STATE_DISCONNECTED

	test.equal(stream:isBroken(), true, "the disconnected state is observed by polling")
	test.equal(stream:write(samples, 100), 0, "and takes no more writes")
end)

test.it("reopens an AAudio stream after a disconnected write and resumes where it played", function()
	local library, state = fakeLibrary()
	local player = Player.new({
		stream = function(sampleRate, channels, device)
			return assert(AAudio.openWith(library, sampleRate, channels, device))
		end,
		stagingSeconds = 0.5,
	})

	player:enqueue(rampSource(8000))
	player:play()
	player:update()
	test.equal(state.opens, 1)
	test.equal(state.writeCalls, 1)
	test.equal(state.lastWriteFirst, 0, "the first stream starts at the beginning")

	state.read = 600
	state.writeResult = ERROR_DISCONNECTED
	player:update()

	test.equal(state.closed, 1, "the disconnected stream was closed")
	test.equal(state.opens, 2, "a fresh stream was opened")
	test.equal(player:position(), 600 / 8000, "the position is the frame the device heard")

	player:update()
	test.equal(state.writeCalls, 2)
	test.equal(state.lastWriteFirst, 600, "the new stream resumes from the played frame")
end)

test.it("marks the stream broken when the XRun count grows during playback", function()
	local library, state = fakeLibrary()
	local stream = open(library)

	state.xruns = 5
	test.equal(stream:write(samples, 100), 100)
	test.equal(stream:isBroken(), false, "the count taken as playback starts is the baseline")

	state.xruns = 6
	test.equal(stream:isBroken(), true, "a new underrun breaks the handle so playback resyncs")
end)
