local test = require("lde-test")

local isSupported = jit.os == "Linux" or jit.os == "Windows" or jit.os == "OSX"

test.skipIf(not isSupported)("the entry point exposes the player and the formats", function()
	local treble = require("treble")
	test.truthy(treble.Player)
	test.truthy(treble.play)
	test.truthy(treble.update)
	test.truthy(treble.Audio.fromPath)
end)

test.skipIf(not isSupported)("a one shot sound lets go of the device once it was heard", function()
	local treble = require("treble")
	local output = require("treble.output")
	local FakeStream = require("tests.fixtures.stream")

	local open, stream = output.open, nil
	output.open = function(sampleRate, channels)
		stream = FakeStream.new(sampleRate, channels, { isBlocking = true })
		-- Not every device waits here for what it holds.
		stream.drain = function() end
		return stream
	end
	local ok, err = pcall(function()
		local player = treble.play("tests/fixtures/tone.flac")
		treble.update()
		test.equal(player:isFinished(), false, "it is still playing")

		stream:play(stream.queued)
		treble.update()
		test.equal(player:isFinished(), true, "it has ended")
		test.equal(stream.isClosed, true, "and the device is closed")
	end)
	output.open = open
	if not ok then error(err, 0) end
end)
