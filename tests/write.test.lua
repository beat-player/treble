local test = require("lde-test")
local audio = require("treble.audio")
local Tags = require("treble.tags")
local buffer = require("string.buffer")
local vorbis = require("treble.write.vorbis")

local FIXTURES = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") .. "fixtures/"

---@param name string
---@return string
local function copy(name)
	local source = assert(io.open(FIXTURES .. name, "rb"))
	local data = source:read("*a")
	source:close()
	local path = os.tmpname() .. "-" .. name
	local out = assert(io.open(path, "wb"))
	out:write(data)
	out:close()
	return path
end

--- How many frames the file decodes to, read to the end.
---@param path string
---@return number
local function framesOf(path)
	local source = assert(audio.fromPath(path))
	local pcm = require("ffi").new("int16_t[?]", 4096 * source.channels)
	local decoded = 0
	while true do
		local got = source:read(pcm, 4096)
		if got == nil or got == 0 then break end
		decoded = decoded + got
	end
	source:close()
	return decoded
end

for _, name in ipairs({ "tagged.opus", "tone.opus", "tagged.flac", "tone.flac" }) do
	test.it("writes tags into " .. name, function()
		local path = copy(name)
		local before = assert(audio.inspect(path))
		local beforeTags = audio.tags(path) or {}
		local frames = framesOf(path)

		assert(audio.writeTags(path, { title = "Nüe Title", artist = "Someone", track = 7, date = false }))

		local tags = assert(audio.tags(path))
		test.equal(tags.title, "Nüe Title")
		test.equal(tags.artist, "Someone")
		test.equal(tags.track, 7)
		test.equal(tags.date, nil)
		test.equal(tags.album, beforeTags.album)
		test.equal(tags.genre, beforeTags.genre)
		test.equal(tags.picture ~= nil, beforeTags.picture ~= nil)
		test.equal(framesOf(path), frames)

		local after = assert(audio.inspect(path))
		test.equal(after.fingerprint, before.fingerprint)
		test.equal(after.duration, before.duration)
		test.equal(after.tags.title, "Nüe Title")
		os.remove(path)
	end)

	test.it("keeps " .. name .. " playable when the tags outgrow their pages", function()
		local path = copy(name)
		local before = assert(audio.inspect(path))
		-- The title comes before the comment, so a reader that stops early still finds a tag.
		local long = string.rep("long comment ", 20000)
		assert(audio.writeTags(path, { title = "Short", comment = long }))
		test.equal(assert(audio.tags(path)).comment, long)
		local after = assert(audio.inspect(path))
		test.equal(after.fingerprint, before.fingerprint)
		test.equal(after.duration, before.duration)

		-- And back down again, which takes pages away.
		assert(audio.writeTags(path, { comment = false }))
		test.equal((audio.tags(path) or {}).comment, nil)
		test.equal(assert(audio.inspect(path)).fingerprint, before.fingerprint)
		os.remove(path)
	end)
end

---@param name string
---@return string
local function fixture(name)
	local file = assert(io.open(FIXTURES .. name, "rb"))
	local data = assert(file:read("*a"))
	file:close()
	return data
end

---@param data string
---@return string
local function tempImage(data)
	local path = os.tmpname() .. "-cover"
	local out = assert(io.open(path, "wb"))
	out:write(data)
	out:close()
	return path
end

for _, name in ipairs({ "tagged.opus", "tagged.flac", "tagged.mp3", "tagged.m4a" }) do
	test.it("writes and reads back a front cover in " .. name, function()
		local path = copy(name)
		local png = fixture("cover.png")
		local pngPath = tempImage(png)
		local before = assert(audio.inspect(path))
		assert(audio.writeTags(path, { cover = pngPath }))
		local tags = assert(audio.tags(path))
		local picture = assert(tags.picture)
		test.equal(picture.mime, "image/png")
		test.equal(picture.data, png)
		test.equal(assert(audio.inspect(path)).fingerprint, before.fingerprint, "the audio is untouched")

		local jpeg = "\255\216\255\224\0\16JFIF\0" .. string.rep("jpeg", 32)
		local jpegPath = tempImage(jpeg)
		assert(audio.writeTags(path, { cover = jpegPath }))
		tags = assert(audio.tags(path))
		picture = assert(tags.picture)
		test.equal(picture.mime, "image/jpeg")
		test.equal(picture.data, jpeg)
		test.equal(assert(audio.inspect(path)).fingerprint, before.fingerprint)

		os.remove(pngPath)
		os.remove(jpegPath)
		os.remove(path)
	end)
end

test.it("rejects a cover that is not JPEG or PNG", function()
	local path = copy("tagged.opus")
	local bad = tempImage("GIF89a not a cover")
	local ok, err = audio.writeTags(path, { cover = bad })
	test.falsy(ok)
	test.includes(err or "", "JPEG or PNG")
	local tags = assert(audio.tags(path))
	test.truthy(tags.picture, "the existing cover is left alone")
	os.remove(bad)
	os.remove(path)
end)

test.it("removes a front cover with false", function()
	local path = copy("tagged.opus")
	assert(audio.writeTags(path, { cover = false }))
	test.equal((audio.tags(path) or {}).picture, nil)
	os.remove(path)
end)

test.it("refuses a field it does not know", function()
	local path = copy("tone.opus")
	local ok, err = audio.writeTags(path, { colour = "red" } --[[@as any]])
	test.falsy(ok)
	test.truthy(err:find("colour", 1, true))
	os.remove(path)
end)

---@param path string
---@return string
local function temporaryPath(path)
	local dir, base = path:match("^(.*[/\\])([^/\\]+)$")
	if dir == nil or base == nil then error("expected a path with a directory and name") end
	local stem, ext = base:match("^(.+)(%.[^%.]+)$")
	if stem == nil or ext == nil then error("expected an extension") end
	return dir .. "." .. stem .. ".treble-write" .. ext
end

test.it("writes through a hidden temporary file with the same extension", function()
	local path = copy("tone.opus")
	local expected = temporaryPath(path)
	local original = io.open
	local opened = nil
	io.open = function(name, mode)
		if mode == "wb" then opened = name end
		return original(name, mode)
	end
	local called, wrote, writeErr = pcall(audio.writeTags, path, { title = "Hidden temporary" })
	io.open = original
	assert(called, tostring(wrote))
	assert(wrote, writeErr)
	test.equal(opened, expected)
	test.equal((audio.tags(path) or {}).title, "Hidden temporary")
	os.remove(path)
end)

test.it("removes the temporary file when writing fails", function()
	local path = copy("tone.opus")
	local expected = temporaryPath(path)
	local before = (audio.tags(path) or {}).title
	local original = io.open
	local created = false
	io.open = function(name, mode)
		if name == expected and mode == "wb" then
			local handle = assert(original(name, mode))
			created = true
			return {
				write = function()
					handle:close()
					return nil, "disk full"
				end,
				close = function() return true end
			}
		end
		return original(name, mode)
	end
	local called, wrote, writeErr = pcall(audio.writeTags, path, { title = "Will fail" })
	io.open = original
	assert(called, tostring(wrote))
	test.falsy(wrote)
	test.equal(writeErr, "disk full")
	test.equal(created, true)
	test.equal(original(expected, "rb"), nil, "the temporary file is removed after a failed write")
	test.equal((audio.tags(path) or {}).title, before)
	os.remove(path)
end)

---@param path string
---@return string
local function read(path)
	local file = assert(io.open(path, "rb"))
	local data = assert(file:read("*a"))
	file:close()
	return data
end

---@param data string
---@param name string
---@return number
local function countComment(data, name)
	local _, count = data:gsub(name .. "=", "")
	return count
end

for _, name in ipairs({ "tagged.opus", "tagged.flac" }) do
	test.it("reads and rewrites track totals written before the number in " .. name, function()
		local path = copy(name)

		-- Removing the number and setting a total leaves the total alone; adding the number
		-- after it puts TRACKTOTAL before TRACKNUMBER, the order a tagger updating in place makes.
		assert(audio.writeTags(path, { track = false, trackCount = 10 }))
		assert(audio.writeTags(path, { track = 3 }))

		local tags = assert(audio.tags(path))
		test.equal(tags.track, 3)
		test.equal(tags.trackCount, 10)

		assert(audio.writeTags(path, { trackCount = 12 }))
		tags = assert(audio.tags(path))
		test.equal(tags.trackCount, 12)
		test.equal(tags.track, 3)
		test.equal(countComment(read(path), "TRACKTOTAL") + countComment(read(path), "TOTALTRACKS"), 1)

		-- The same for disc totals, including replacing the old field in place.
		assert(audio.writeTags(path, { disc = false, discCount = 4 }))
		assert(audio.writeTags(path, { disc = 1 }))
		tags = assert(audio.tags(path))
		test.equal(tags.disc, 1)
		test.equal(tags.discCount, 4)

		assert(audio.writeTags(path, { discCount = 2 }))
		tags = assert(audio.tags(path))
		test.equal(tags.discCount, 2)
		test.equal(tags.disc, 1)
		test.equal(countComment(read(path), "DISCTOTAL") + countComment(read(path), "TOTALDISCS"), 1)

		os.remove(path)
	end)
end

test.it("rewrites a slash total when the total changes or is removed", function()
	local out = buffer.new()
	vorbis.put(out, {
		vendor = "test",
		list = { "TRACKNUMBER=3/10", "DISCNUMBER=1/4", "TOTALTRACKS=9" },
		rest = "",
	})
	local packed = assert(vorbis.rewrite(out:tostring(), 1, { trackCount = 12, discCount = 2 }))
	local parsed = assert(vorbis.parse(packed, 1))
	local tags = Tags.fromVorbisComments(parsed.list, "test")

	test.equal(tags.track, 3)
	test.equal(tags.trackCount, 12)
	test.equal(tags.disc, 1)
	test.equal(tags.discCount, 2)
	test.equal(#parsed.list, 4, "the old total comment is replaced, not kept beside the number")
	local totals = 0
	for _, comment in ipairs(parsed.list) do
		test.falsy(comment:find("/", 1, true), "no stale slash total is left behind")
		if comment:lower():find("total", 1, true) then totals = totals + 1 end
	end
	test.equal(totals, 2, "one track total and one disc total are written")

	local clearedOut = buffer.new()
	vorbis.put(clearedOut, {
		vendor = "test",
		list = { "TRACKNUMBER=3/10", "DISCNUMBER=1/4" },
		rest = "",
	})
	local cleared = assert(vorbis.parse(assert(vorbis.rewrite(clearedOut:tostring(), 1, {
		trackCount = false,
		discCount = false,
	})), 1))
	local clearedTags = Tags.fromVorbisComments(cleared.list, "test")
	test.equal(clearedTags.track, 3)
	test.equal(clearedTags.trackCount, nil)
	test.equal(clearedTags.disc, 1)
	test.equal(clearedTags.discCount, nil)
	for _, comment in ipairs(cleared.list) do
		test.falsy(comment:find("/", 1, true), "removing the total drops the slash total too")
	end
end)
