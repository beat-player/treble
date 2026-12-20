-- The front-cover picture the writers embed: the image file read from the path a change names,
-- identified by its signature, and packed the way FLAC and Vorbis comments carry it. A picture is
-- only ever a front cover, so other pictures already in a file are left where they were.
local cover = {}

local BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

---@param value number
---@return string
local function be32(value)
	return string.char(
		math.floor(value / 16777216) % 256,
		math.floor(value / 65536) % 256,
		math.floor(value / 256) % 256,
		value % 256)
end

--- The picture type at the start of a FLAC METADATA_BLOCK_PICTURE body.
---@param raw string
---@return number?
function cover.blockType(raw)
	if #raw < 4 then return nil end
	local a, b, c, d = string.byte(raw, 1, 4)
	---@cast a number
	---@cast b number
	---@cast c number
	---@cast d number
	return a * 16777216 + b * 65536 + c * 256 + d
end

--- The picture type a base64 METADATA_BLOCK_PICTURE comment names.
---@param value string # The comment's value, after the equals sign
---@return number?
function cover.commentType(value)
	-- The first four bytes of the block are the picture type; they come out of the first six
	-- base64 characters, so the rest of a large picture is never decoded here.
	local acc, bits, count = 0, 0, 0
	local bytes = {}
	for at = 1, #value do
		local byte = value:byte(at) or 0
		if byte == 61 then break end
		local digit
		if byte >= 65 and byte <= 90 then digit = byte - 65
		elseif byte >= 97 and byte <= 122 then digit = byte - 71
		elseif byte >= 48 and byte <= 57 then digit = byte + 4
		elseif byte == 43 then digit = 62
		elseif byte == 47 then digit = 63
		else return nil end
		acc = acc * 64 + digit
		bits = bits + 6
		while bits >= 8 and count < 4 do
			bits = bits - 8
			count = count + 1
			bytes[count] = math.floor(acc / (2 ^ bits)) % 256
			acc = acc % (2 ^ bits)
		end
		if count >= 4 then break end
	end
	local a, b, c, d = bytes[1], bytes[2], bytes[3], bytes[4]
	if a == nil or b == nil or c == nil or d == nil then return nil end
	return a * 16777216 + b * 65536 + c * 256 + d
end

--- Reads a JPEG or PNG image from a path, with the MIME type its signature names.
---@param file string
---@return { mime: string, data: string }? picture
---@return string? err
function cover.read(file)
	local handle, err = io.open(file, "rb")
	if handle == nil then return nil, err end
	local data = handle:read("*a") or ""
	handle:close()

	local mime
	if string.sub(data, 1, 3) == "\255\216\255" then
		mime = "image/jpeg"
	elseif string.sub(data, 1, 8) == "\137PNG\r\n\26\n" then
		mime = "image/png"
	else
		return nil, "cover must be a JPEG or PNG image"
	end
	return { mime = mime, data = data }
end

--- A FLAC METADATA_BLOCK_PICTURE body holding the image as the front cover.
---@param picture { mime: string, data: string }
---@return string
function cover.block(picture)
	local mime = picture.mime
	local data = picture.data
	return be32(3)
		.. be32(#mime)
		.. mime
		.. be32(0) -- empty description
		.. be32(0)
		.. be32(0)
		.. be32(0)
		.. be32(0) -- width, height, colour depth and palette size are left for readers to decode
		.. be32(#data)
		.. data
end

---@param data string
---@return string
function cover.base64(data)
	local out = {}
	local at = 1
	local length = #data
	while at <= length do
		local a = data:byte(at) or 0
		local b = data:byte(at + 1)
		local c = data:byte(at + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local i1 = math.floor(n / 262144) % 64
		local i2 = math.floor(n / 4096) % 64
		local i3 = math.floor(n / 64) % 64
		local i4 = n % 64
		out[#out + 1] = string.sub(BASE64, i1 + 1, i1 + 1)
		out[#out + 1] = string.sub(BASE64, i2 + 1, i2 + 1)
		out[#out + 1] = b ~= nil and string.sub(BASE64, i3 + 1, i3 + 1) or "="
		out[#out + 1] = c ~= nil and string.sub(BASE64, i4 + 1, i4 + 1) or "="
		at = at + 3
	end
	return table.concat(out)
end

--- The Vorbis comment a picture is stored in.
---@param picture { mime: string, data: string }
---@return string
function cover.comment(picture)
	return "METADATA_BLOCK_PICTURE=" .. cover.base64(cover.block(picture))
end

return cover
