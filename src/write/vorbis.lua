-- The "KEY=value" list Ogg and FLAC keep their tags in, read from its packed form and written back
-- with some fields changed. Every comment a change does not name is kept as it was, in its place;
-- a changed field takes the place of the first comment it replaces, and a field the list did not
-- have goes at the end.
local buffer = require("string.buffer")
local cover = require("treble.write.cover")

local vorbis = {}

-- New fields are added in this order, so the same change always writes the same file.
local ORDER = { "title", "artist", "album", "albumArtist", "track", "trackCount", "disc", "discCount", "date", "genre", "comment" }

-- The keys each field is read from (see Tags.fromVorbisComments). Writing a field removes all of
-- them and writes the first.
---@type table<string, string[]>
local KEYS = {
	title = { "TITLE" },
	artist = { "ARTIST" },
	album = { "ALBUM" },
	albumArtist = { "ALBUMARTIST", "ALBUM ARTIST" },
	track = { "TRACKNUMBER" },
	trackCount = { "TRACKTOTAL", "TOTALTRACKS" },
	disc = { "DISCNUMBER" },
	discCount = { "DISCTOTAL", "TOTALDISCS" },
	date = { "DATE", "YEAR" },
	genre = { "GENRE" },
	comment = { "COMMENT", "DESCRIPTION" }
}

---@type table<string, string>
local FIELD_OF = {}
for field, keys in pairs(KEYS) do
	for _, key in ipairs(keys) do FIELD_OF[key] = field end
end

---@param data string
---@param at number # One based
local function le32(data, at)
	local a, b, c, d = string.byte(data, at, at + 3)
	return a + b * 256 + c * 65536 + d * 16777216
end

---@param out string.buffer
---@param value number
local function putLe32(out, value)
	out:put(string.char(value % 256, math.floor(value / 256) % 256, math.floor(value / 65536) % 256, math.floor(value / 16777216) % 256))
end

---@class treble.write.Comments
---@field vendor string
---@field list string[]
---@field rest string # Whatever follows the list in the packet, kept as it is

--- Reads a packed comment list starting at `at`.
---@param data string
---@param at number # One based
---@return treble.write.Comments? comments
---@return string? err
function vorbis.parse(data, at)
	if at + 8 > #data + 1 then return nil, "comment block is cut short" end
	local vendorLength = le32(data, at)
	at = at + 4
	if at + vendorLength + 4 > #data + 1 then return nil, "comment block is cut short" end
	local vendor = string.sub(data, at, at + vendorLength - 1)
	at = at + vendorLength
	local count = le32(data, at)
	at = at + 4
	local list = {}
	for i = 1, count do
		if at + 4 > #data + 1 then return nil, "comment block is cut short" end
		local length = le32(data, at)
		at = at + 4
		if at + length > #data + 1 then return nil, "comment block is cut short" end
		list[i] = string.sub(data, at, at + length - 1)
		at = at + length
	end
	return { vendor = vendor, list = list, rest = string.sub(data, at) }
end

---@param value string|number
---@return string
local function textOf(value)
	if type(value) == "number" then return string.format("%d", value) end
	return value
end

-- The total field a number keeps in a slash.
local COUNT_OF = { track = "trackCount", disc = "discCount" }

-- The value a changed field is written as, or nil when it is removed. A track or disc number keeps
-- the total its comment carried after a slash unless the total is changed as well.
---@param field string
---@param changes treble.TagChanges
---@param old string? # The field's first comment value before the change
---@return string?
local function valueOf(field, changes, old)
	local value = changes[field]
	if value == false then return nil end
	local countField = COUNT_OF[field]
	if countField ~= nil and changes[countField] == nil and old ~= nil then
		local total = old:match("/%s*(%d+)%s*$")
		if total ~= nil then return textOf(value) .. "/" .. total end
	end
	return textOf(value)
end

--- Removes the slash total from an unchanged number comment when a total field is being rewritten.
--- Leaving it would keep an old total alongside the new comment.
---@param value string
---@return string
local function withoutTotal(value)
	return (value:gsub("/%s*%d+%s*$", ""))
end

--- The list with the changes applied. New fields go before the first picture: a picture is a
--- comment too, and a reader that only looks at the start of a file finds text tags that come
--- before it.
---@param list string[]
---@param changes treble.TagChanges
---@return string[]? list
---@return string? err
function vorbis.apply(list, changes)
	local picture = nil
	if changes.cover ~= nil and changes.cover ~= false then
		local loaded, err = cover.read(changes.cover)
		if loaded == nil then return nil, err end
		picture = loaded
	end
	local coverComment = picture ~= nil and cover.comment(picture) or nil

	local out = {}
	---@type table<string, boolean>
	local written = {}
	local pictureAt = nil
	local coverPlaced = false
	for _, comment in ipairs(list) do
		local equals = string.find(comment, "=", 1, true)
		local key = equals ~= nil and string.upper(string.sub(comment, 1, equals - 1)) or nil
		local value = equals ~= nil and string.sub(comment, equals + 1) or nil
		local field = key ~= nil and FIELD_OF[key] or nil
		if key == "METADATA_BLOCK_PICTURE" and changes.cover ~= nil and value ~= nil
			and cover.commentType(value) == 3
		then
			-- Only the front cover is replaced; a back cover or a booklet picture is kept.
			if coverComment ~= nil and not coverPlaced then
				if pictureAt == nil then pictureAt = #out + 1 end
				out[#out + 1] = coverComment
				coverPlaced = true
			end
		elseif field == nil or changes[field] == nil then
			local staleTotal = (field == "track" and changes.trackCount ~= nil)
				or (field == "disc" and changes.discCount ~= nil)
			if staleTotal then
				local prefix = comment:match("^[^=]*=")
				if prefix ~= nil then comment = prefix .. withoutTotal(comment:sub(#prefix + 1)) end
			end
			if key == "METADATA_BLOCK_PICTURE" and pictureAt == nil then pictureAt = #out + 1 end
			out[#out + 1] = comment
		elseif not written[field] then
			written[field] = true
			local changed = valueOf(field, changes, value)
			if changed ~= nil then out[#out + 1] = KEYS[field][1] .. "=" .. changed end
		end
	end
	for _, field in ipairs(ORDER) do
		if not written[field] and changes[field] ~= nil and changes[field] ~= false then
			local comment = KEYS[field][1] .. "=" .. assert(valueOf(field, changes, nil))
			if pictureAt ~= nil then
				table.insert(out, pictureAt, comment)
				pictureAt = pictureAt + 1
			else
				out[#out + 1] = comment
			end
		end
	end
	if coverComment ~= nil and not coverPlaced then
		if pictureAt ~= nil then
			table.insert(out, pictureAt, coverComment)
		else
			out[#out + 1] = coverComment
		end
	end
	return out
end

--- Packs a comment list the way `parse` reads it.
---@param out string.buffer
---@param comments treble.write.Comments
function vorbis.put(out, comments)
	putLe32(out, #comments.vendor)
	out:put(comments.vendor)
	putLe32(out, #comments.list)
	for _, comment in ipairs(comments.list) do
		putLe32(out, #comment)
		out:put(comment)
	end
	out:put(comments.rest)
end

--- Reads, changes and packs a comment list in one go.
---@param data string
---@param at number
---@param changes treble.TagChanges
---@return string? packed
---@return string? err
function vorbis.rewrite(data, at, changes)
	local comments, err = vorbis.parse(data, at)
	if comments == nil then return nil, err end
	local list
	list, err = vorbis.apply(comments.list, changes)
	if list == nil then return nil, err end
	comments.list = list
	local out = buffer.new()
	vorbis.put(out, comments)
	return out:tostring()
end

return vorbis
