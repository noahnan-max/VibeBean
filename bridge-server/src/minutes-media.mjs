import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { constants, createReadStream, lstatSync, readdirSync, unlinkSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { promisify } from 'node:util';
import { sha256 } from './auth.mjs';
import { BridgeError, childEnv, MAX_MINUTES_SEGMENT_SEC, privateDirectory } from './config.mjs';

const exec = promisify(execFile);
const prefix = id => sha256(id) + '-part-';
export const partFileName = (id, no) => prefix(id) + String(no).padStart(6, '0') + '.ogg';

function partFiles(dir, id) {
  const stem = prefix(id);
  return readdirSync(dir).filter(name => name.startsWith(stem) && /^\d{6,}\.ogg$/.test(name.slice(stem.length)));
}

function checkOutput(path) {
  const info = lstatSync(path);
  if (!info.isFile() || info.nlink !== 1 || info.uid !== process.getuid()) throw new BridgeError('INVALID_AUDIO_FILE');
}

export function removeParts(dir, id) {
  for (const name of partFiles(dir, id)) {
    const path = join(dir, name);
    checkOutput(path);
    unlinkSync(path);
  }
}

async function probe(path, signal) {
  try {
    const { stdout } = await exec('/opt/homebrew/bin/ffprobe', [
      '-v', 'error', '-protocol_whitelist', 'file', '-f', 'ogg', '-select_streams', 'a:0',
      '-show_entries', 'stream=codec_name:format=duration', '-of', 'json', path,
    ], { env: childEnv(), signal, timeout: 60_000, maxBuffer: 65536 });
    const { streams, format } = JSON.parse(stdout);
    const duration = Number(format?.duration);
    if (streams?.[0]?.codec_name === 'opus' && Number.isFinite(duration) && duration > 0) return duration;
  } catch (error) {
    signal?.throwIfAborted();
    if (error.code === 'ENOENT') throw new BridgeError('FFPROBE_UNAVAILABLE', 503);
  }
  throw new BridgeError('INVALID_OGG_OPUS', 422);
}

const RATE = 48_000;
const PRE_ROLL = 3840;
const MAX_FILE_BYTES = 6 * 1024 ** 3;
const invalid = () => { throw new BridgeError('INVALID_OGG_OPUS', 422); };

// Ogg uses the non-reflected CRC-32 polynomial, initial value zero and no final XOR.
const crcTable = Uint32Array.from({ length: 256 }, (_, i) => {
  let crc = i << 24;
  for (let bit = 0; bit < 8; bit++) crc = (crc << 1) ^ (crc < 0 ? 0x04c11db7 : 0);
  return crc;
});

function pageCrc(page) {
  let crc = 0;
  for (let i = 0; i < page.length; i++) crc = (crc << 8) ^ crcTable[(crc >>> 24) ^ page[i]];
  return crc >>> 0;
}

async function* pages(filePath, signal) {
  const stream = createReadStream(filePath, {
    flags: constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK, signal,
  });
  let tail = Buffer.alloc(0), first = true;
  for await (const chunk of stream) {
    tail = tail.length ? Buffer.concat([tail, chunk]) : chunk;
    while (tail.length >= 27) {
      if (tail.toString('latin1', 0, 4) !== 'OggS') throw new BridgeError('INVALID_OGG', 422);
      let size = 27 + tail[26];
      if (tail.length < size) break;
      for (let i = 0; i < tail[26]; i++) size += tail[27 + i];
      if (tail.length < size) break;
      const page = tail.subarray(0, size);
      tail = tail.subarray(size);
      const expected = page.readUInt32LE(22);
      page.writeUInt32LE(0, 22);
      if (pageCrc(page) !== expected) invalid();
      page.writeUInt32LE(expected, 22);
      first = false;
      yield page;
    }
  }
  if (first && tail.toString('latin1', 0, 4) !== 'OggS') throw new BridgeError('INVALID_OGG', 422);
  if (tail.length) invalid();
}

function streamCount(head) {
  if (head.length < 19 || head.toString('latin1', 0, 8) !== 'OpusHead' ||
      head[8] !== 1 || !head[9]) invalid();
  if (head[18] === 0) {
    if (head.length !== 19 || head[9] > 2) invalid();
    return 1;
  }
  const streams = head[19], coupled = head[20];
  if (head.length !== 21 + head[9] || !streams || coupled > streams || streams + coupled > 255 ||
      head.subarray(21).some(channel => channel !== 255 && channel >= streams + coupled)) invalid();
  return streams;
}

function checkTags(tags) {
  if (tags.length < 16 || tags.toString('latin1', 0, 8) !== 'OpusTags') invalid();
  let position = 12 + tags.readUInt32LE(8);
  if (position + 4 > tags.length) invalid();
  const count = tags.readUInt32LE(position);
  position += 4;
  for (let i = 0; i < count; i++) {
    if (position + 4 > tags.length) invalid();
    position += 4 + tags.readUInt32LE(position);
    if (position > tags.length) invalid();
  }
}

// RFC 6716 §3 and Appendix B. Only the last stream omits its final frame length.
function packetSamples(packet, streams) {
  let position = 0, samples;
  function byte() {
    if (position >= packet.length) invalid();
    return packet[position++];
  }
  function frameSize() {
    const size = byte();
    return size < 252 ? size : size + 4 * byte();
  }
  for (let i = 0; i < streams; i++) {
    const toc = byte(), mode = toc >> 3, code = toc & 3;
    const frame = mode < 12 ? [480, 960, 1920, 2880][mode & 3] :
      mode < 16 ? 480 << (mode & 1) : 120 << (mode & 3);
    const flags = code === 3 ? byte() : 0;
    const count = code === 3 ? flags & 63 : code === 0 ? 1 : 2;
    if (!count || frame * count > 5760 || (i && samples !== frame * count)) invalid();
    samples = frame * count;
    let padding = 0;
    if (flags & 64) {
      let n;
      do { n = byte(); padding += n === 255 ? 254 : n; } while (n === 255);
    }
    const vbr = code === 2 || (flags & 128);
    let bytes = 0;
    if (vbr) for (let j = 1; j < count; j++) bytes += frameSize();
    const remaining = vbr ? 1 : count;
    const last = i + 1 < streams ? frameSize() : (packet.length - position - padding - bytes) / remaining;
    if (!Number.isInteger(last) || last < 0 || last > 1275) invalid();
    position += bytes + last * remaining + padding;
    if (position > packet.length) invalid();
  }
  return samples;
}

// Keep only one page and the unfinished packet across reads. Granules count decoded
// samples before pre-skip. Only the final packet may be trimmed at its trailing edge.
export async function verifyOggBytes(filePath, expectedSha256, expectedBytes, signal, onAudio) {
  const digest = createHash('sha256');
  let byteSize = 0, sequence = 0, serial, head, tags, streams, eos = false;
  let decoded = 0, granule = 0, fragments = [], partialSize = 0;
  for await (const page of pages(filePath, signal)) {
    signal?.throwIfAborted();
    byteSize += page.length;
    digest.update(page);
    const flags = page[5], first = sequence === 0;
    serial ??= page.readUInt32LE(14);
    if (eos || page[4] !== 0 || (flags & ~7) || !page[26] || page.readUInt32LE(14) !== serial ||
        page.readUInt32LE(18) !== sequence || !!(flags & 2) !== first || !!(flags & 1) !== !!partialSize) invalid();
    sequence++;
    eos = !!(flags & 4);
    granule = Number(page.readBigInt64LE(6));
    if (!Number.isSafeInteger(granule)) invalid();
    const audio = [];
    let start = 27 + page[26], end = start, header = false;
    for (let i = 27; i < 27 + page[26]; i++) {
      end += page[i];
      if (partialSize + end - start > (tags ? 61_440 * streams : 120 * 1024 ** 2)) invalid();
      if (page[i] === 255) continue;
      let packet = page.subarray(start, end);
      if (partialSize) {
        fragments.push(packet);
        packet = Buffer.concat(fragments, partialSize + packet.length);
        fragments = [];
        partialSize = 0;
      }
      start = end;
      if (!tags) {
        if (i !== 26 + page[26] || eos) invalid();
        header = true;
        if (!head) {
          streams = streamCount(packet);
          head = Buffer.from(packet);
        } else {
          checkTags(packet);
          tags = Buffer.from(packet);
        }
      } else {
        const before = decoded;
        decoded += packetSamples(packet, streams);
        audio.push({ data: packet, start: before, end: decoded });
      }
    }
    if (end > start) {
      fragments.push(page.subarray(start, end));
      partialSize += end - start;
    }
    if (!head || (eos && (partialSize || !audio.length))) invalid();
    if (eos) {
      if (granule <= audio.at(-1).start || granule > decoded) invalid();
    } else if (granule !== (header ? 0 : audio.length ? decoded : -1)) invalid();
    if (audio.length && onAudio) await onAudio(audio);
  }
  if (!eos || partialSize || !tags) invalid();
  const preSkip = head.readUInt16LE(10), totalSamples = granule - preSkip;
  if (totalSamples <= 0) invalid();
  const hash = digest.digest('hex');
  if ((expectedBytes !== undefined && byteSize !== expectedBytes) ||
      (expectedSha256 !== undefined && hash !== expectedSha256)) throw new BridgeError('MINUTES_AUDIO_CHANGED', 422);
  return { byteSize, sha256: hash, preSkip, totalSamples, durationSec: totalSamples / RATE, head, tags, serial };
}

export async function verifyAssembledOgg(filePath, expectedSha256, expectedBytes, signal) {
  const info = await verifyOggBytes(filePath, expectedSha256, expectedBytes, signal);
  const probeSec = await probe(filePath, signal);
  if (Math.abs(probeSec * RATE - info.totalSamples - info.preSkip) > 1)
    throw new BridgeError('MINUTES_DURATION_MISMATCH', 422);
  return { ...info, probeSec };
}

export function checkSegment({ byteSize, durationSec, probeSec }) {
  if (!(byteSize > 0 && byteSize <= MAX_FILE_BYTES && durationSec > 0 && durationSec <= 21_600 &&
      probeSec > 0 && probeSec <= 21_600)) throw new BridgeError('MINUTES_SEGMENT_LIMIT', 422);
}

export function computeSegmentPlan(durationSec, maxSegmentSec = 19_800) {
  const samples = Math.round(durationSec * RATE);
  if (!Number.isSafeInteger(samples) || samples <= 0 || !Number.isSafeInteger(maxSegmentSec) ||
      maxSegmentSec <= 0 || maxSegmentSec > MAX_MINUTES_SEGMENT_SEC)
    throw new BridgeError('INVALID_MINUTES_DURATION', 422);
  const partCount = Math.ceil(samples / (maxSegmentSec * RATE));
  return { partCount, partSec: Math.ceil(samples / (RATE * partCount)) };
}

// Buffer at most one Ogg page. A packet of exactly 255*n bytes needs a final zero lace.
class OggWriter {
  sequence = 0;
  flags = 2;
  laces = [];
  payload = [];
  granule = -1;
  lastFlush = 0;
  byteSize = 0;

  constructor(file, serial, remainingBytes, beforePage) {
    this.file = file;
    this.serial = serial;
    this.remainingBytes = remainingBytes;
    this.beforePage = beforePage;
  }

  async packet(data, granule, eos = false) {
    let start = 0, offset = 0;
    while (data.length - offset >= 255) {
      this.laces.push(255);
      offset += 255;
      if (this.laces.length === 255) {
        this.payload.push(data.subarray(start, offset));
        await this.flush(false);
        start = offset;
      }
    }
    this.laces.push(data.length - offset);
    this.payload.push(data.subarray(start));
    this.granule = granule;
    if (eos || granule === 0 || this.laces.length === 255 || granule - this.lastFlush >= RATE)
      await this.flush(eos);
  }

  async flush(eos) {
    const header = Buffer.alloc(27 + this.laces.length);
    header.write('OggS');
    header[5] = this.flags | (eos ? 4 : 0);
    header.writeBigInt64LE(BigInt(this.granule), 6);
    header.writeUInt32LE(this.serial, 14);
    header.writeUInt32LE(this.sequence++, 18);
    header[26] = this.laces.length;
    header.set(this.laces, 27);
    const page = Buffer.concat([header, ...this.payload]);
    page.writeUInt32LE(pageCrc(page), 22);
    this.byteSize += page.length;
    if (this.byteSize > MAX_FILE_BYTES) throw new BridgeError('MINUTES_SEGMENT_LIMIT', 422);
    if (this.byteSize > this.remainingBytes) throw new BridgeError('STORAGE_QUOTA_EXCEEDED', 507);
    this.beforePage?.(page.length);
    await this.file.writeFile(page);
    this.flags = this.laces.at(-1) === 255 ? 1 : 0;
    if (this.granule >= 0) this.lastFlush = this.granule;
    this.granule = -1;
    this.laces = [];
    this.payload = [];
  }
}

function segment(partNo, start, end, filePath, info) {
  checkSegment(info);
  if (info.totalSamples !== end - start) throw new BridgeError('MINUTES_DURATION_MISMATCH', 422);
  return { partNo, startSec: start / RATE, endSec: end / RATE, durationMs: Math.round((end - start) / 48),
    byteSize: info.byteSize, sha256: info.sha256, filePath };
}

export async function splitOggLossless(inputPath, outDir, recordingId, durationSec, maxSegmentSec,
  { signal, verified, beforeSplit, beforePage } = {}) {
  const source = verified ?? await verifyAssembledOgg(inputPath, undefined, undefined, signal);
  if (Math.round(durationSec * RATE) !== source.totalSamples) throw new BridgeError('MINUTES_DURATION_MISMATCH', 422);
  const { partCount } = computeSegmentPlan(source.durationSec, maxSegmentSec);
  if (partCount === 1) return [segment(1, 0, source.totalSamples, basename(inputPath), source)];

  privateDirectory(outDir);
  removeParts(outDir, recordingId);
  // Duplicated tags, pre-roll and page headers can exceed the original copy estimate.
  let remainingBytes = beforeSplit?.({ partCount, tagsBytes: source.tags.length }) ?? Infinity;
  const parts = [], history = [];
  let writer, start = 0, end, origin, filePath;
  async function startPart() {
    const number = parts.length + 1;
    end = Math.round(number * source.totalSamples / partCount);
    // RFC 7845 §§4.2, 4.4, 4.6. Restart from whole upstream packets. The skip
    // includes both pre-roll and any fraction of the packet crossing the cut.
    origin = history[0]?.start ?? 0;
    const head = Buffer.from(source.head);
    head.writeUInt16LE(source.preSkip + start - origin, 10);
    filePath = partFileName(recordingId, number);
    const file = await open(join(outDir, filePath), 'wx', 0o600);
    writer = new OggWriter(file, (source.serial + number) >>> 0, remainingBytes, beforePage);
    await writer.packet(head, 0);
    await writer.packet(source.tags, 0);
    for (const packet of history) await writer.packet(packet.data, packet.end - origin);
  }

  async function consume(packets) {
    for (const packet of packets) {
      signal?.throwIfAborted();
      if (!writer) await startPart();
      const through = Math.min(packet.end, source.preSkip + end);
      const last = through === source.preSkip + end;
      await writer.packet(packet.data, through - origin, last);
      history.push(packet);
      while (history.length > 1 && history[1].start <= through - PRE_ROLL) history.shift();
      if (last) {
        await writer.file.close();
        remainingBytes -= writer.byteSize;
        writer = undefined;
        const info = await verifyAssembledOgg(join(outDir, filePath), undefined, undefined, signal);
        parts.push(segment(parts.length + 1, start, end, filePath, info));
        start = end;
      }
    }
  }

  try {
    // Recheck the input digest during the second streaming pass before publishing any part.
    await verifyOggBytes(inputPath, source.sha256, source.byteSize, signal, consume);
    if (parts.length !== partCount || writer) throw new BridgeError('MINUTES_SEGMENT_COUNT');
    return parts;
  } catch (error) {
    if (writer) await writer.file.close();
    removeParts(outDir, recordingId);
    signal?.throwIfAborted();
    if (error instanceof BridgeError) throw error;
    if (['ENOSPC', 'EDQUOT'].includes(error.code)) throw new BridgeError('STORAGE_QUOTA_EXCEEDED', 507);
    throw new BridgeError('MINUTES_SPLIT_FAILED');
  }
}
