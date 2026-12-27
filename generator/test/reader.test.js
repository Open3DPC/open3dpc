import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { bitsFromInteger, encode, raster } from '../open3dpc.js';
import { Frame, Open3DPCReader, Open3DPCStabilizer, Raster, analyzeRaster, validate } from '../open3dpc-reader.js';
import { directory } from './fixtures.js';

const spec = new URL('../../spec/', import.meta.url);
const vectors = JSON.parse(readFileSync(new URL('vectors/v2.json', spec))).vectors;

/** A grey picture: the pixels of a frame, its turns and its poses. */
class Grey {
  constructor(width, height, pixels) { Object.assign(this, { width, height, pixels }); }
  frame() { return new Frame(this.pixels, this.width, this.height); }
  quarter() {
    const out = new Uint8Array(this.pixels.length);
    for (let y = 0; y < this.height; y++) for (let x = 0; x < this.width; x++) out[x * this.height + this.height - 1 - y] = this.pixels[y * this.width + x];
    return new Grey(this.height, this.width, out);
  }
  /** A bright screen or glare: a box blur `radius` pixels wide, lifted by `lift`. Dark parts come out thinner. */
  glared(radius, lift) {
    const { width, height, pixels } = this;
    const out = new Uint8Array(pixels.length);
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
      let total = 0;
      let count = 0;
      for (let dy = -radius; dy <= radius; dy++) for (let dx = -radius; dx <= radius; dx++) {
        const sx = x + dx;
        const sy = y + dy;
        if (sx < 0 || sy < 0 || sx >= width || sy >= height) continue;
        total += pixels[sy * width + sx];
        count++;
      }
      out[y * width + x] = Math.min(255, Math.round(total / count + lift));
    }
    return new Grey(width, height, out);
  }
  /** Seen through a pinhole at 3.2 diagonals, on a canvas of `paper`. */
  posed({ yaw = 0, pitch = 0, roll = 0, paper = 255 } = {}) {
    const [a, b, c] = [yaw, pitch, roll].map((d) => (d * Math.PI) / 180);
    const reach = Math.hypot(this.width, this.height);
    const side = Math.ceil(reach + 40);
    const far = reach * 3.2;
    // The plane's axes in camera space, then one ray and one intersection per pixel.
    const turn = (x, y) => {
      const x1 = x * Math.cos(c) - y * Math.sin(c);
      const y1 = x * Math.sin(c) + y * Math.cos(c);
      const z2 = y1 * Math.sin(b);
      return [x1 * Math.cos(a) + z2 * Math.sin(a), y1 * Math.cos(b), z2 * Math.cos(a) - x1 * Math.sin(a)];
    };
    const u = turn(1, 0);
    const v = turn(0, 1);
    const n = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]];
    const dot = (p, q) => p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
    const out = new Uint8Array(side * side).fill(paper);
    for (let py = 0; py < side; py++) for (let px = 0; px < side; px++) {
      const ray = [px - side / 2, py - side / 2, far];
      const t = (far * n[2]) / dot(ray, n);
      const hit = [ray[0] * t, ray[1] * t, ray[2] * t - far];
      const sx = dot(hit, u) + this.width / 2;
      const sy = dot(hit, v) + this.height / 2;
      const x0 = Math.floor(sx);
      const y0 = Math.floor(sy);
      if (x0 < 0 || y0 < 0 || x0 + 1 >= this.width || y0 + 1 >= this.height) continue;
      const at = y0 * this.width + x0;
      const top = this.pixels[at] + (this.pixels[at + 1] - this.pixels[at]) * (sx - x0);
      const bottom = this.pixels[at + this.width] + (this.pixels[at + this.width + 1] - this.pixels[at + this.width]) * (sx - x0);
      out[py * side + px] = Math.round(top + (bottom - top) * (sy - y0));
    }
    return new Grey(side, side, out);
  }
}

/** A code on a margin, in module pixels, optionally inverted. */
function drawn(payload, h, w, { scale = 20, margin = 1.2, invert = false, twoSided = false, mirrored = false } = {}) {
  const code = raster(encode(payload, h, w, { twoSided }), { scale });
  if (mirrored) for (let y = 0; y < code.height; y++) code.pixels.subarray(y * code.width, (y + 1) * code.width).reverse();
  const pad = Math.round(margin * scale);
  const width = code.width + 2 * pad;
  const height = code.height + 2 * pad;
  const pixels = new Uint8Array(width * height).fill(255);
  for (let y = 0; y < code.height; y++) pixels.set(code.pixels.subarray(y * code.width, (y + 1) * code.width), (y + pad) * width + pad);
  return new Grey(width, height, invert ? pixels.map((p) => 255 - p) : pixels);
}
const upright = ({ width, height, pixels }) => new Raster(Uint8ClampedArray.from({ length: pixels.length * 4 }, (_, i) => (i % 4 === 3 ? 255 : pixels[i >> 2])), width, height);

const fixturesOf = (manifest) => JSON.parse(readFileSync(`${directory}${manifest}`)).map((f) => {
  const data = readFileSync(directory + f.file);
  const header = /^P5\n(\d+) (\d+)\n255\n/.exec(data.subarray(0, 40).toString('latin1'));
  return { ...f, image: new Grey(Number(header[1]), Number(header[2]), new Uint8Array(data.subarray(header[0].length))) };
});
const fixtures = fixturesOf('manifest.json');
const fixture = (name) => fixtures.find((f) => f.file === `${name}.pgm`).image;

/** A dark data row or column is as long as a side of the frame, and as thick as a thick one: never taken for it. */
test('data rows are not frame sides', () => {
  for (const [h, w] of [[4, 6], [6, 4], [3, 7], [5, 5], [4, 5]]) for (let value = 1; value < 10000; value += 74) {
    const bits = bitsFromInteger(value, 14);
    const code = raster(encode(bits, h, w), { scale: 24 });
    const [pad, width, height] = [12, code.width + 24, code.height + 24];
    const pixels = new Uint8ClampedArray(width * height * 4).fill(255);
    code.pixels.forEach((grey, i) => pixels.fill(grey, ((Math.floor(i / code.width) + pad) * width + (i % code.width) + pad) * 4, ((Math.floor(i / code.width) + pad) * width + (i % code.width) + pad) * 4 + 3));
    assert.equal(analyzeRaster(new Raster(pixels, width, height)).bits, bits, `${value} on ${h}x${w}`);
  }
});

test('every vector matrix validates in four rotations', () => {
  for (const { id, matrixRows, payload, h, w } of vectors) {
    let rows = matrixRows;
    for (let turn = 0; turn < 4; turn++) {
      assert.deepEqual(validate(rows), { stage: 'validated', bits: payload, rows: h, columns: w, twoSided: false, mirrored: false }, `${id} turn ${turn}`);
      rows = Array.from(rows[0], (_, c) => rows.map((row) => row[c]).reverse().join(''));
    }
  }
});

test('generated pictures read at seven angles and four turns, never wrongly', () => {
  assert.equal(fixtures.length, 10);
  for (const f of fixtures) {
    let { image } = f;
    for (let turn = 0; turn < 4; turn++, image = image.quarter()) {
      let read = 0;
      for (const roll of [0, 3, 5, 8, 12, 20, 33]) {
        const found = new Open3DPCReader().read(image.posed({ roll }).frame());
        for (const { bits, rows, columns } of found) assert.deepEqual([bits, rows, columns], [f.payload, f.h, f.w], `${f.file} ${roll}`);
        if (found.length === 1) read++;
      }
      if (f.h > 2) assert.ok(read >= 4, `${f.file} turn ${turn * 90}: ${read} of 7`);
    }
  }
});

test('two-sided pictures read from the front and from behind, at seven angles and four turns', () => {
  const pictures = fixturesOf('manifest-v3.json');
  assert.equal(pictures.length, 16);
  for (const f of pictures) {
    let { image } = f;
    let read = 0;
    for (let turn = 0; turn < 4; turn++, image = image.quarter()) for (const roll of [0, 3, 5, 8, 12, 20, 33]) {
      const found = new Open3DPCReader({ requireTwoSided: true }).read(image.posed({ roll }).frame());
      for (const { bits, rows, columns, twoSided, mirrored } of found) assert.deepEqual([bits, rows, columns, twoSided, mirrored], [f.payload, f.h, f.w, true, f.mirrored], `${f.file} ${turn * 90}+${roll}`);
      read += found.length;
    }
    assert.ok(read >= 26, `${f.file}: ${read} of 28`);
  }
});

test('two-sided codes read in perspective from either side, dark on light and light on dark', () => {
  let read = 0;
  let total = 0;
  for (const [pose, invert] of [[{}, false], [{ yaw: 20, roll: 12 }, false], [{ pitch: 30 }, false], [{ yaw: 10, roll: 200 }, true]]) for (const mirrored of [false, true]) for (let i = 0; i < 16; i++) {
    const [h, w] = [[4, 6], [3, 5], [6, 4], [4, 4]][i % 4];
    const payload = bitsFromInteger(17 + i * 31, 9);
    const found = new Open3DPCReader().read(drawn(payload, h, w, { invert, twoSided: true, mirrored }).posed({ ...pose, paper: invert ? 0 : 255 }).frame());
    for (const r of found) assert.deepEqual([r.bits, r.rows, r.columns, r.twoSided, r.mirrored], [payload, h, w, true, mirrored], JSON.stringify([pose, invert, mirrored, i]));
    read += found.length;
    total++;
  }
  assert.ok(read >= total * 0.97, `${read} of ${total}`);
});

test('a two-sided code under glare is not taken for an ordinary one, nor for a wider one', () => {
  let read = 0;
  let total = 0;
  for (const [payload, h, w] of [[bitsFromInteger(9999, 14), 4, 6], ['010011011', 3, 5], ['1'.repeat(14), 3, 7]]) for (const mirrored of [false, true]) for (const scale of [6, 8, 10]) for (const [radius, lift] of [[1, 40], [2, 40], [2, 80]]) {
    const found = new Open3DPCReader().read(drawn(payload, h, w, { scale, twoSided: true, mirrored }).glared(radius, lift).frame());
    for (const r of found) assert.deepEqual([r.bits, r.rows, r.columns, r.twoSided, r.mirrored], [payload, h, w, true, mirrored], `${h}×${w} at ${scale}, glare ${radius}/${lift}`);
    read += found.length;
    total++;
  }
  assert.ok(read >= total * 0.8, `${read} of ${total}`);
});

test('a reader that requires two-sided codes takes no others; the corners are the outside of the thick frame', () => {
  const payload = bitsFromInteger(4242, 14);
  const reader = () => new Open3DPCReader({ requireTwoSided: true });
  assert.equal(reader().read(drawn(payload, 4, 6).frame()).length, 0);
  assert.equal(reader().read(drawn(payload, 4, 6, { twoSided: true }).frame()).length, 1);
  for (const scale of [6, 12, 20]) {
    const picture = drawn(payload, 4, 6, { scale, margin: 3, twoSided: true });
    const [found] = new Open3DPCReader().read(picture.frame());
    const pad = 3 * scale;
    const truth = [[pad, pad], [picture.width - pad, pad], [picture.width - pad, picture.height - pad], [pad, picture.height - pad]];
    found.corners.forEach(({ x, y }, i) => assert.ok(Math.hypot(x - truth[i][0], y - truth[i][1]) < scale * 0.9, JSON.stringify([scale, i, x, y, truth[i]])));
  }
});

test('forty codes read in perspective, either way round', () => {
  for (const [pose, invert] of [[{}, false], [{ yaw: 20, roll: 12 }, false], [{ pitch: 30 }, false], [{ yaw: 10 }, true]]) {
    for (let i = 0; i < 40; i++) {
      const payload = bitsFromInteger(128 + Math.floor(i / 5) * 8 + (i % 5), 9);
      const image = drawn(payload, 3, 5, { invert }).posed({ ...pose, paper: invert ? 0 : 255 });
      assert.deepEqual(new Open3DPCReader().read(image.frame()).map((r) => r.bits), [payload], JSON.stringify([pose, invert, i]));
    }
  }
});

test('colour: two materials of one brightness read by hue', () => {
  const grey = drawn(bitsFromInteger(9999, 14), 4, 6);
  const data = new Uint8ClampedArray(grey.pixels.length * 4);
  grey.pixels.forEach((p, i) => data.set(p > 99 ? [233, 167, 203, 255] : [227, 209, 231, 255], i * 4));
  const raster = new Raster(data, grey.width, grey.height);
  const margin = 24;
  assert.equal(analyzeRaster(raster.cropped(margin, margin, grey.width - margin, grey.height - margin)).bits, bitsFromInteger(9999, 14));
  const ink = data.slice();
  grey.pixels.forEach((p, i) => ink.set(p > 99 ? [255, 240, 220, 255] : [150, 20, 30, 255], i * 4));
  assert.deepEqual(new Open3DPCReader().read(Frame.fromImageData({ data: ink, width: grey.width, height: grey.height })).map((r) => r.value), [9999n]);
});

test('a data row is not a side of the frame', () => {
  for (const [h, w] of [[4, 6], [6, 4], [3, 7], [5, 5], [4, 5]]) for (const n of [...Array.from({ length: 54 }, (_, i) => 1 + i * 185), 963]) {
    const payload = bitsFromInteger(n, 14);
    assert.equal(analyzeRaster(upright(drawn(payload, h, w, { scale: 24, margin: 0.5 }))).bits, payload, `${n} on ${h}×${w}`);
  }
});

test('glare does not make a row of dark cells longer', () => {
  // A row of dark cells from edge to edge has no borders to count: its length comes from the module, and
  // glare thins every dark run, so a module taken from the thickness of the frame came out short.
  let read = 0;
  for (const [payload, h, w] of [['1'.repeat(14), 2, 11], ['1'.repeat(14), 3, 7], [bitsFromInteger(16383, 14), 2, 9]]) {
    for (const scale of [5, 7, 10]) for (const radius of [1, 2, 3]) for (const lift of [40, 80, 110]) {
      const readings = new Open3DPCReader().read(drawn(payload, h, w, { scale }).glared(radius, lift).frame());
      for (const r of readings) assert.deepEqual([r.bits, r.rows, r.columns], [payload, h, w], `${h}×${w} at ${scale}, glare ${radius}/${lift}`);
      read += readings.length > 0;
    }
  }
  assert.ok(read >= 40, `${read} of 81 read`);
});

test('the shapes a session accepts give the module, so glare cannot change the shape', () => {
  // Told the shape, the reader takes the module from the frame itself: its outside and its opening move
  // apart under glare by the same amount, so their mean does not. Without the hint the same frames come
  // out as a longer code or as nothing.
  const codes = [['1'.repeat(14), 2, 11], ['1'.repeat(14), 3, 7], [bitsFromInteger(16383, 14), 2, 9], [bitsFromInteger(9999, 14), 4, 5]];
  let plain = 0;
  let hinted = 0;
  for (const [payload, h, w] of codes) for (const scale of [5, 7, 10]) for (const radius of [1, 2, 3]) for (const lift of [40, 80, 110]) {
    const frame = drawn(payload, h, w, { scale }).glared(radius, lift).frame();
    const readings = new Open3DPCReader({ geometries: [[h, w]] }).read(frame);
    for (const r of readings) assert.deepEqual([r.bits, r.rows, r.columns], [payload, h, w], `${h}×${w} at ${scale}, glare ${radius}/${lift}`);
    hinted += readings.length > 0;
    plain += new Open3DPCReader().read(frame).some((r) => r.bits === payload && r.rows === h && r.columns === w);
  }
  assert.ok(hinted >= plain + 10, `${hinted} read with the shape, ${plain} without`);
  assert.ok(hinted >= 80, `${hinted} of 108 read with the shape`);
});

test('a shape the code does not have is never forced on it', () => {
  // A shape one row or column off is the likeliest wrong guess: told only that one, the reader reads nothing.
  for (const [payload, h, w] of [[bitsFromInteger(9999, 14), 4, 5], [bitsFromInteger(16383, 14), 2, 9], ['1'.repeat(14), 3, 7], [bitsFromInteger(4242, 14), 4, 6]]) {
    for (const [dh, dw] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) for (const scale of [5, 8]) for (const [radius, lift] of [[0, 0], [2, 80], [3, 110]]) {
      let picture = drawn(payload, h, w, { scale });
      if (radius) picture = picture.glared(radius, lift);
      const readings = new Open3DPCReader({ geometries: [[h + dh, w + dw]] }).read(picture.posed({ roll: 20, yaw: 15 }).frame());
      assert.deepEqual(readings, [], `${h}×${w} told ${h + dh}×${w + dw} at ${scale}, glare ${radius}/${lift}`);
    }
  }
});

test('options refuse other lengths and shapes; the region bounds the search', () => {
  const frame = fixture('number-9999-6x4').posed({ roll: 8 }).frame();
  const count = (options, roi) => new Open3DPCReader(options).read(frame, roi).length;
  assert.equal(count(), 1);
  assert.equal(count({ payloadLengths: [14] }), 1);
  assert.equal(count({ payloadLengths: [9, 13] }), 0);
  assert.equal(count({ geometries: [[6, 4]] }), 1);
  assert.equal(count({ geometries: [[4, 6]] }), 0);
  assert.equal(count({}, { left: 0, top: 0, right: 60, bottom: frame.height }), 0);
});

test('each shape has its own lengths', () => {
  const read = (payloadLengthsByGeometry, name, more) =>
    new Open3DPCReader({ payloadLengthsByGeometry, ...more }).read(fixture(name).posed({ roll: 8 }).frame()).map(({ bits }) => bits);
  const own = { '3x5': [9], '4x6': [14, 18] };
  assert.deepEqual(read(own, 'number-9999-4x6'), ['10011100001111']);
  assert.deepEqual(read(own, 'bits9-3x5'), ['010011011']);
  assert.deepEqual(read({ '3x5': [14], '4x6': [9] }, 'number-9999-4x6'), []);
  assert.deepEqual(read({ '3x5': [14], '4x6': [9] }, 'bits9-3x5'), []);
  assert.deepEqual(read({ '3x5': [9] }, 'number-9999-4x6'), []);
  assert.deepEqual(read(own, 'number-9999-4x6', { requireTwoSided: true }), []);
  assert.throws(() => new Open3DPCReader({ payloadLengthsByGeometry: { '4,6': [14] } }), TypeError);
});

test('the corners are the outside of the frame, also on a plate with its own edge', () => {
  const plate = drawn(bitsFromInteger(4242, 14), 4, 6, { scale: 12, margin: 3 });
  const width = plate.width + 160;
  const pixels = new Uint8Array(width * (plate.height + 160)).fill(150);
  for (let y = 0; y < plate.height; y++) pixels.set(plate.pixels.subarray(y * plate.width, (y + 1) * plate.width), (y + 80) * width + 80);
  const [found] = new Open3DPCReader().read(new Frame(pixels, width, plate.height + 160));
  assert.equal(found.value, 4242n);
  const truth = [[116, 116], [width - 116, 116], [width - 116, plate.height + 44], [116, plate.height + 44]];
  found.corners.forEach(({ x, y }, i) => assert.ok(Math.hypot(x - truth[i][0], y - truth[i][1]) < 14, JSON.stringify([i, x, y, truth[i]])));
});

test('one reader reads frames and regions of changing size', () => {
  const reader = new Open3DPCReader();
  const big = fixture('bits88-10x10');
  const small = fixture('bits9-3x5');
  for (const image of [big, small, big, small]) assert.equal(reader.read(image.frame()).length, 1);
});

test('a track survives frames and confirms on the second', () => {
  const frame = fixture('bits9-3x5').frame();
  const reader = new Open3DPCReader();
  const stabilizer = new Open3DPCStabilizer();
  assert.equal(stabilizer.observe(reader.read(frame), 1000), null);
  assert.equal(stabilizer.observe(reader.read(frame), 1100).bits, '010011011');
  assert.equal(stabilizer.observe([], 1300).bits, '010011011');
  assert.equal(stabilizer.observe([], 1900), null);
});

test('nothing reads from a blank picture, noise or a blank matrix', () => {
  assert.equal(new Open3DPCReader().read(new Frame(new Uint8Array(640 * 360).fill(255), 640, 360)).length, 0);
  assert.equal(new Open3DPCReader().read(new Frame(new Uint8Array(64), 8, 8)).length, 0);
  let seed = 7;
  const noise = Uint8Array.from({ length: 320 * 320 }, () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) >> 16);
  assert.equal(new Open3DPCReader().read(new Frame(noise, 320, 320)).length, 0);
  assert.equal(validate(['O00000', '000000', '000000', '000000']).stage, 'emptyDataRegion');
});
