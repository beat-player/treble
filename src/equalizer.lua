-- A small graphic equalizer: one biquad per band, run over decoded PCM before
-- the volume stage. The coefficients follow the RBJ cookbook, which is the same shape
-- most software equalizers use; keeping the state here means a changed band is heard
-- on the next decoded chunk rather than only after a track restart.
--
-- A band is a peak by default, but the shelves and the pass filters are there too so a
-- parametric profile (AutoEq, EqualizerAPO) can be dropped underneath the fixed faders.
-- A preamp, in decibels, scales the chunk before the filters: boosting bands without it
-- clips the int16 output.
--
-- The filters have nothing to do with the device: the caller names a sample rate when
-- it processes a chunk, and a new rate or channel count resets the state. That is what
-- lets one Player move between files without leaking a filter's history across them.
local ffi = require("ffi")

local abs = math.abs
local cos = math.cos
local floor = math.floor
local max = math.max
local min = math.min
local pi = math.pi
local sin = math.sin
local sqrt = math.sqrt

local MIN_GAIN = -24
local MAX_GAIN = 24
local MIN_FREQUENCY = 10
local MIN_PREAMP = -24
local MAX_PREAMP = 12
local MIN_SAMPLE = -32768
local MAX_SAMPLE = 32767
local FLAT_GAIN = 0.01

-- Biquad shapes. The cleaned bands carry the numeric code, so building the
-- coefficients (and asking whether a band does anything) compares numbers, not
-- strings. Nothing in the per-sample loop looks at the type at all: a type only
-- changes which five coefficients the band gets.
local TYPE_PEAK = 1
local TYPE_LOWSHELF = 2
local TYPE_HIGHSHELF = 3
local TYPE_LOWPASS = 4
local TYPE_HIGHPASS = 5

local TYPE_CODES = {
	peak = TYPE_PEAK,
	lowshelf = TYPE_LOWSHELF,
	highshelf = TYPE_HIGHSHELF,
	lowpass = TYPE_LOWPASS,
	highpass = TYPE_HIGHPASS,
}

--- A list of bands with an optional preamp on the same table: `bands.preamp`.
---@class treble.Equalizer.Bands
---@field preamp number? # dB applied before the filters, clamped -24..+12
---@field [integer] treble.Equalizer.Band

---@class treble.Equalizer.Band
---@field frequency number # Centre or corner, in hertz
---@field gain number # dB at the centre or corner; shelves and peaks only
---@field q number? # Bandwidth; 1.0 for a peak, 0.707 for a shelf or pass filter
---@field type string? # 'peak' (default), 'lowshelf', 'highshelf', 'lowpass' or 'highpass'
---@field kind number? # Numeric type code, filled in when the bands are copied

---@class treble.Equalizer
---@field bands treble.Equalizer.Band[]
---@field preamp number # dB applied before the filters, clamped -24..+12
---@field preampGain number? # Linear form of preamp, built with the coefficients
---@field coefficients ffi.cdata*? # double[count * 5]: b0, b1, b2, a1, a2 for each band that does anything
---@field count number # How many bands the coefficients hold
---@field sampleRate number?
---@field channels number?
---@field history ffi.cdata*? # double[channels * count * 4]: x1, x2, y1, y2 for each channel's band
---@field order number[]? # Which of the bands each row of the coefficients is for
---@field before { order: number[], history: ffi.cdata*, total: number, sampleRate: number, channels: number, gain: number }? # The shape that was heard last, until the next one is built
---@field gainFrom number? # The preamp the next chunk starts with, on its way to preampGain
---@field scratch ffi.cdata*? # double[scratchSize]: a chunk while it goes through the bands
---@field scratchSize number
local Equalizer = {}
Equalizer.__index = Equalizer

---@param bands treble.Equalizer.Bands?
---@return treble.Equalizer
function Equalizer.new(bands)
	local equalizer = setmetatable({
	bands = {},
	preamp = 0,
	preampGain = 1,
	coefficients = nil,
	count = 0,
	sampleRate = nil,
	channels = nil,
	history = nil,
	scratch = nil,
	scratchSize = 0,
	}, Equalizer)

	if bands ~= nil then equalizer:setBands(bands) end
	return equalizer
end

---@param value any
---@param fallback number
---@return number
local function number(value, fallback)
	if type(value) ~= "number" or value ~= value then return fallback end
	return value
end

--- Replaces the bands. Where there are as many as before, the sound goes on through the
--- new ones from where the old ones had got to: a filter that starts over in the middle of
--- a wave is heard as a click. Another number of bands is another shape, which starts anew.
---
--- `bands.preamp` is the optional hash field, so a profile with a preamp and no
--- bands still has something to do.
---@param bands treble.Equalizer.Bands
function Equalizer:setBands(bands)
	local clean = {}
	for at = 1, #bands do
			local band = bands[at]
			if type(band) == "table" then
				local frequency = number(band.frequency, 0)
				local gain = number(band.gain, 0)
				if frequency > 0 then
					local kind = TYPE_CODES[band.type] or TYPE_PEAK
					local fallbackQ = kind == TYPE_PEAK and 1.0 or 0.707
					clean[#clean + 1] = {
					frequency = max(MIN_FREQUENCY, frequency),
					gain = max(MIN_GAIN, min(MAX_GAIN, gain)),
					q = max(0.1, number(band.q, fallbackQ)),
					type = band.type,
					kind = kind,
					}
				end
			end
		end
	local history, rate, channels = self.history, self.sampleRate, self.channels
	if history ~= nil and rate ~= nil and channels ~= nil and self.order ~= nil then
		self.before = { order = self.order, history = history, total = #self.bands, sampleRate = rate, channels = channels, gain = self.preampGain or 1 }
	end
	self.bands = clean
	self.preamp = max(MIN_PREAMP, min(MAX_PREAMP, number(bands.preamp, 0)))
	self.preampGain = nil
	self.sampleRate = nil
	self.channels = nil
	self.coefficients = nil
	self.history = nil
end

--- True when nothing about the equalizer would change a sample: every band flat
--- and no preamp. A band with no gain still counts if it is a pass filter, and a
--- preamp alone counts, because each of those does something.
---@return boolean
function Equalizer:isFlat()
	if self.preamp ~= 0 then return false end

	for at = 1, #self.bands do
			local band = self.bands[at]
			if band.kind == TYPE_LOWPASS or band.kind == TYPE_HIGHPASS then return false end
			if abs(band.gain) >= FLAT_GAIN then return false end
		end
	return true
end

function Equalizer:reset()
	local history = self.history
	if history ~= nil then ffi.fill(history, ffi.sizeof(history)) end
	self.before, self.gainFrom = nil, nil
end

--- One row per band that changes something, already normalised by a0.
---@param bands treble.Equalizer.Band[]
---@param sampleRate number
---@return number[][]
---@return number[] order # Which band each is for
local function buildCoefficients(bands, sampleRate)
	local made, order = {}, {}
	local nyquist = sampleRate / 2

	for at = 1, #bands do
			local band = bands[at]
			local kind = band.kind or TYPE_PEAK
			-- A pass filter has no gain to be flat, so it is never skipped for one.
			local silent = kind ~= TYPE_LOWPASS and kind ~= TYPE_HIGHPASS
				and abs(band.gain) < FLAT_GAIN
			if not silent and band.frequency < nyquist * 0.95 then
				local gain = band.gain
				local frequency = band.frequency
				local q = band.q or 1.0
				local omega = 2 * pi * frequency / sampleRate
				local alpha = sin(omega) / (2 * q)
				local cosOmega = cos(omega)

				local b0, b1, b2, a0, a1, a2
				if kind == TYPE_LOWPASS then
					b0 = (1 - cosOmega) / 2
					b1 = 1 - cosOmega
					b2 = (1 - cosOmega) / 2
					a0 = 1 + alpha
					a1 = -2 * cosOmega
					a2 = 1 - alpha
				elseif kind == TYPE_HIGHPASS then
					b0 = (1 + cosOmega) / 2
					b1 = -(1 + cosOmega)
					b2 = (1 + cosOmega) / 2
					a0 = 1 + alpha
					a1 = -2 * cosOmega
					a2 = 1 - alpha
				else
					local a = 10 ^ (gain / 40)
					if kind == TYPE_LOWSHELF then
						local sqrtA = sqrt(a)
						b0 = a * ((a + 1) - (a - 1) * cosOmega + 2 * sqrtA * alpha)
						b1 = 2 * a * ((a - 1) - (a + 1) * cosOmega)
						b2 = a * ((a + 1) - (a - 1) * cosOmega - 2 * sqrtA * alpha)
						a0 = (a + 1) + (a - 1) * cosOmega + 2 * sqrtA * alpha
						a1 = -2 * ((a - 1) + (a + 1) * cosOmega)
						a2 = (a + 1) + (a - 1) * cosOmega - 2 * sqrtA * alpha
					elseif kind == TYPE_HIGHSHELF then
						local sqrtA = sqrt(a)
						b0 = a * ((a + 1) + (a - 1) * cosOmega + 2 * sqrtA * alpha)
						b1 = -2 * a * ((a - 1) + (a + 1) * cosOmega)
						b2 = a * ((a + 1) + (a - 1) * cosOmega - 2 * sqrtA * alpha)
						a0 = (a + 1) - (a - 1) * cosOmega + 2 * sqrtA * alpha
						a1 = 2 * ((a - 1) - (a + 1) * cosOmega)
						a2 = (a + 1) - (a - 1) * cosOmega - 2 * sqrtA * alpha
					else
						b0 = 1 + alpha * a
						b1 = -2 * cosOmega
						b2 = 1 - alpha * a
						a0 = 1 + alpha / a
						a1 = -2 * cosOmega
						a2 = 1 - alpha / a
					end
				end

				made[#made + 1] = { b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0}
				order[#made] = at
			end
		end

	return made, order
end

--- What the bands had heard and said last, for the ones that take over from them. What goes
--- into a band is what came out of the one before it, and a band that does nothing gives
--- what it gets, so that is known for those too that only begin to do something now.
---@param before { order: number[], history: ffi.cdata*, total: number }
---@param order number[]
---@param history ffi.cdata*
---@param channels number
local function carry(before, order, history, channels)
	local old, oldCount, count = before.history, #before.order, #order
	if oldCount == 0 then return end
	for channel = 0, channels - 1 do
			local from = channel * oldCount * 4
			local x1, x2 = old[from], old[from + 1]
			local taken, made = 1, 1
			for band = 1, before.total do
					local y1, y2 = x1, x2
					if before.order[taken] == band then
						local h = from + (taken - 1) * 4
						y1, y2 = old[h + 2], old[h + 3]
						taken = taken + 1
					end
					if order[made] == band then
						local h = (channel * count + made - 1) * 4
						history[h], history[h + 1], history[h + 2], history[h + 3] = x1, x2, y1, y2
						made = made + 1
					end
					x1, x2 = y1, y2
				end
		end
end

---@param sampleRate number
---@param channels number
function Equalizer:configure(sampleRate, channels)
	if sampleRate <= 0 or channels <= 0 then return end
	if self.sampleRate == sampleRate and self.channels == channels and self.coefficients ~= nil then
		return
	end

	self.sampleRate = sampleRate
	self.channels = channels
	self.preampGain = 10 ^ (self.preamp / 20)
	local made, order = buildCoefficients(self.bands, sampleRate)
	local count = #made
	local coefficients = ffi.new("double[?]", max(1, count * 5))
	for band = 1, count do
			for at = 1, 5 do coefficients[(band - 1) * 5 + at - 1] = made[band][at] end
		end
	self.coefficients = coefficients
	self.count = count
	self.order = order
	-- A new array is a zeroed one: another file or another shape starts over.
	local history = ffi.new("double[?]", max(1, channels * count * 4))
	self.history = history
	local before = self.before
	self.before, self.gainFrom = nil, nil
	if before ~= nil and before.sampleRate == sampleRate and before.channels == channels and before.total == #self.bands then
		carry(before, order, history, channels)
		if before.gain ~= self.preampGain then self.gainFrom = before.gain end
	end
end

--- Applies the bands in place. The caller's samples stay int16 so the volume stage,
--- the PCM tap, and the device all keep seeing the shape treble has already used.
---
--- This runs on every sample that plays, so it is laid out for the JIT: the chunk is taken into
--- doubles once, each band of each channel is one loop over it with its coefficients and history
--- in locals, and the result is rounded back once. Nothing in it allocates once the scratch has
--- grown to the chunk size.
---@param samples ffi.cdata*
---@param frames number
---@param channels number
---@param sampleRate number
function Equalizer:process(samples, frames, channels, sampleRate)
	if frames <= 0 or channels <= 0 then return end

	self:configure(sampleRate, channels)
	local count = self.count
	local preamp = self.preampGain or 1
	local gainFrom = self.gainFrom
	if count == 0 and preamp == 1 and gainFrom == nil then return end

	local total = frames * channels
	if self.scratchSize < total then
		self.scratch = ffi.new("double[?]", total)
		self.scratchSize = total
	end
	local scratch = assert(self.scratch)
	if gainFrom ~= nil then
		-- From one preamp to the other over this chunk, rather than at once.
		self.gainFrom = nil
		local step = (preamp - gainFrom) / total
		for at = 0, total - 1 do scratch[at] = samples[at] * (gainFrom + step * at) end
	elseif preamp == 1 then
		for at = 0, total - 1 do scratch[at] = samples[at] end
	else
		for at = 0, total - 1 do scratch[at] = samples[at] * preamp end
	end

	if count > 0 then
		local coefficients = assert(self.coefficients)
		local history = assert(self.history)
		for channel = 0, channels - 1 do
				for band = 0, count - 1 do
						local c = band * 5
						local b0, b1, b2 = coefficients[c], coefficients[c + 1], coefficients[c + 2]
						local a1, a2 = coefficients[c + 3], coefficients[c + 4]
						local h = (channel * count + band) * 4
						local x1, x2, y1, y2 = history[h], history[h + 1], history[h + 2], history[h + 3]
						for at = channel, total - 1, channels do
								local x = scratch[at]
								local y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
								x2, x1 = x1, x
								y2, y1 = y1, y
								scratch[at] = y
							end
						history[h], history[h + 1], history[h + 2], history[h + 3] = x1, x2, y1, y2
					end
			end
	end

	for at = 0, total - 1 do
			samples[at] = max(MIN_SAMPLE, min(MAX_SAMPLE, floor(scratch[at] + 0.5)))
		end
end

return Equalizer
