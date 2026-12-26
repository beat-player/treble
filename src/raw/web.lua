-- Output for the web. What is written goes straight to the audio thread of the browser, so a stream plays
-- on while Lua, or the whole page, is busy.
--
-- A browser keeps all sound back until the user has clicked or pressed a key: until then a stream fills
-- up, reports its delay and does not move, and nothing is lost. This also works in a worker.
local web = require("web")

-- Plays the samples of a stream, on the audio thread. Where the sound breaks off or starts, the last value
-- fades out and the next ones fade in: there is no click.
local PROCESSOR = [==[registerProcessor("treble", class extends AudioWorkletProcessor {
	constructor(o) {
		super();
		this.parts = []; this.at = 0; this.step = o.processorOptions.rate / sampleRate;
		this.heard = this.told = this.epoch = 0;
		this.last = []; this.tail = []; this.fade = 0;
		this.paused = this.ended = this.dry = false;
		this.port.onmessage = (e) => { this.out = e.data; this.out.onmessage = (e) => this.take(e.data); this.tell(); };
	}
	take([kind, a]) {
		if (kind == "write") this.parts.push(...a);
		else if (kind == "pause") { if (this.paused != a) this.cut(); this.paused = a; this.tell(); }
		else if (kind == "flush") { this.epoch = a; this.cut(); this.parts = []; this.at = this.heard = 0; this.tell(); }
		else { this.cut(); this.parts = []; this.ended = true; }
	}
	// A new stream starts as it is.
	cut() { if (this.heard || this.epoch) { this.tail = this.last.slice(); this.fade = 1; } }
	tell() { this.told = this.heard; this.out.postMessage([this.epoch, Math.floor(this.heard), this.parts.length > 0 && !this.paused]); }
	process(_, [out]) {
		const channels = out.length, frames = out[0].length;
		for (let i = 0; i < frames; i++) {
			let part = this.parts[0];
			while (part && this.at >= part.length / channels) {
				this.at -= part.length / channels;
				this.parts.shift();
				part = this.parts[0];
			}
			const plays = !!part && !this.paused;
			if (plays == this.dry) {
				if (!this.fade) this.cut();
				this.dry = !plays;
				if (this.out) this.tell();
				this.port.postMessage(plays);
			}
			// Between two samples, if the browser does not play at this rate.
			const at = Math.floor(this.at), between = this.at - at;
			for (let c = 0; c < channels; c++) {
				let x = 0;
				if (plays) {
					x = part[at * channels + c];
					if (between) {
						const next = (at + 1) * channels < part.length ? part[(at + 1) * channels + c] : this.parts[1] ? this.parts[1][c] : x;
						x += (next - x) * between;
					}
					x /= 32768;
				}
				if (this.fade) x = x * (1 - this.fade) + (this.tail[c] || 0) * this.fade;
				out[c][i] = this.last[c] = x;
			}
			if (this.fade) this.fade = Math.max(0, this.fade - 1 / 256);
			if (plays) { this.at += this.step; this.heard += this.step; }
		}
		if (this.out && this.heard - this.told >= 1024) this.tell();
		return !this.ended || this.fade > 0;
	}
})]==]

-- What only the page can do, also for a worker: make a stream, and start the sound after a click. Streams
-- of the same rate share a context, as a program may have a stream for every sound.
local OUTPUT = [==[(() => {
	const contexts = new Map(), streams = new Map();
	const resume = (context) => { if (context.state != "running") context.resume().catch(() => {}); };
	// Only these may start sound. A phone counts the end of a touch.
	for (const name of ["pointerdown", "pointerup", "keydown"])
		addEventListener(name, () => { for (const stream of streams.values()) resume(stream.context); }, true);
	// The program has to write more, also while nobody sees the page. It may be late with that.
	host.awake(() => {
		for (const stream of streams.values()) if (stream.plays || performance.now() - stream.since < 2000) return true;
		return false;
	});

	const contextFor = (rate) => {
		let context = contexts.get(rate);
		if (!context) {
			try { context = new AudioContext({ sampleRate: rate }); } catch (_) { context = new AudioContext(); }
			contexts.set(rate, context);
		}
		resume(context);
		return context;
	};
	const close = (id) => {
		const stream = streams.get(id);
		if (!stream) return;
		streams.delete(id);
		stream.signal.removeEventListener("abort", stream.end);
		// It still fades out.
		setTimeout(() => stream.node?.disconnect(), 100);
		// Lets the device sleep, but not between two sounds.
		setTimeout(() => {
			for (const other of streams.values()) if (other.context == stream.context) return;
			stream.context.suspend().catch(() => {});
		}, 1000);
	};
	const open = async (signal, id, rate, channels, port, processor) => {
		const context = contextFor(rate), stream = { context, signal, node: null, plays: true, since: 0, end: () => close(id) };
		streams.set(id, stream);
		signal.addEventListener("abort", stream.end);
		context.isReady ??= context.audioWorklet.addModule(URL.createObjectURL(new Blob([processor], { type: "text/javascript" })));
		await context.isReady;
		if (!streams.has(id)) return;
		const node = stream.node = new AudioWorkletNode(context, "treble",
			{ numberOfInputs: 0, outputChannelCount: [channels], processorOptions: { rate } });
		node.port.onmessage = (e) => { stream.plays = e.data; stream.since = performance.now(); };
		node.port.postMessage(port, [port]);
		node.connect(context.destination);
	};
	return (signal, what, id, ...rest) => {
		if (what == "close") close(id);
		else open(signal, id, ...rest).catch((e) => { close(id); console.warn("no audio output: " + e); });
	};
})()]==]

-- The side of the program. It gets to know every few milliseconds how much was heard.
local OPEN = [==[(rate, channels, output, processor) => {
	if (!host.isWorker && !self.AudioWorkletNode) return null;
	const { port1, port2 } = new MessageChannel(), id = Math.random();
	const stream = { port: port1, id, output, rate, channels, written: 0, heard: 0, since: 0, epoch: 0, isPaused: false, waiting: [] };
	// Until the audio thread is there, all goes into one message: it would start with the first of many.
	stream.write = (parts) => stream.waiting ? stream.waiting.push(...parts) : port1.postMessage(["write", parts], parts.map((part) => part.buffer));
	port1.onmessage = ({ data: [epoch, heard, plays] }) => {
		const waiting = stream.waiting;
		stream.waiting = null;
		if (waiting?.length) stream.write(waiting);
		if (epoch != stream.epoch) return;
		stream.heard = heard;
		stream.since = plays ? performance.now() : 0;
	};
	stream.delay = () => {
		// It moves on in between, but not for long: there may be no sound at all.
		const since = stream.since && !stream.isPaused ? Math.min(60, performance.now() - stream.since) : 0;
		return Math.max(0, Math.round(stream.written - stream.heard - since * rate / 1000));
	};
	host.page(output, ["open", id, rate, channels, port2, processor], [port2]);
	return stream;
}]==]

local open = web.define(OPEN, { "int", "int", "string", "string" }, "object")

local write = web.define([==[(stream, samples, frames) => {
	stream.write([memory.i16.slice(samples >> 1, (samples >> 1) + frames * stream.channels)]);
	stream.written += frames;
}]==], { "object", "pointer", "int" }, "void")

local delay = web.define("(stream) => stream.delay()", { "object" }, "int")

-- Enough for a program that is slow at times, and little enough to be heard soon. Nobody sees a page which
-- is not visible react, and its frames may be a second apart.
local avail = web.define([==[(stream) => {
	const seconds = host.isWorker ? 0.5 : document.hidden ? 3 : 0.4;
	return Math.max(0, Math.round(stream.rate * seconds) - stream.delay());
}]==], { "object" }, "int")

local pause = web.define([==[(stream, on) => {
	if (stream.isPaused == on) return;
	stream.isPaused = on;
	stream.port.postMessage(["pause", on]);
}]==], { "object", "bool" }, "void")

local flush = web.define([==[(stream) => {
	stream.written = stream.heard = stream.since = 0;
	if (stream.waiting) stream.waiting = [];
	stream.port.postMessage(["flush", ++stream.epoch]);
}]==], { "object" }, "void")

local close = web.define([==[(stream) => {
	stream.port.postMessage(["close"]);
	host.page(stream.output, ["close", stream.id]);
}]==], { "object" }, "void")

---@class treble.raw.web
---@field open fun(sampleRate: number, channels: number, device: string?): treble.OutputStream?, string?
local output = {}

---@class treble.raw.web.Stream: treble.OutputStream
---@field sampleRate number
---@field channels number
---@field private stream web.Object
local Stream = {}
Stream.__index = Stream

--- Frames to write now so that the stream does not run out before the next frame.
function Stream:avail()
	return avail(self.stream)
end

--- Takes everything, also more than `avail` says: `treble.play` hands over a whole
--- sound at once, and cannot wait for the browser, which plays only in between.
---@param samples ffi.cdata*
---@param frames number
function Stream:write(samples, frames)
	write(self.stream, samples, frames)
	return frames
end

function Stream:delay()
	return delay(self.stream)
end

---@param isPaused boolean
function Stream:setPaused(isPaused)
	pause(self.stream, isPaused)
end

--- What was written plays out by itself, and waiting for it would stop the page.
function Stream:drain() end

function Stream:flush()
	flush(self.stream)
end

function Stream:close()
	close(self.stream)
end

---@param sampleRate number
---@param channels number
---@param _device string? # The browser picks the device
---@return treble.raw.web.Stream? stream
---@return string? err
function output.open(sampleRate, channels, _device)
	local stream = open(sampleRate, channels, OUTPUT, PROCESSOR)
	if stream == nil then
		return nil, "The browser has no audio output here. It only offers it to pages from https or localhost"
	end

	return setmetatable({ stream = stream, sampleRate = sampleRate, channels = channels }, Stream)
end

return output
