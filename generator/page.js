// Copyright 2026 Roman Simonov. Licensed under the Apache License, Version 2.0.
import * as o from './open3dpc.js';

const $ = (id) => document.getElementById(id);
const form = $('form');
const mm = (value) => String(Number(value.toFixed(2)));
let selected = { h: 4, w: 6 };
let larger = false;
let current = null;
let shownMode = 'integer';

/** The longest payload this page makes. */
const MAX_BITS = 256;
/** With no length typed, a number takes the bits it needs, and never fewer than this. */
const AUTO_BITS = 14;
const FIELDS = ['format', 'mode', 'value', 'bits', 'nozzle', 'passes', 'module', 'height', 'plate', 'maxWidth', 'maxHeight', 'minCrc'];

function restore() {
  const saved = new URLSearchParams(location.hash.slice(1));
  for (const name of FIELDS) if (saved.has(name)) form.elements[name].value = saved.get(name);
  // A link from before V3, or a broken one, means V2.
  if (!['v2', 'v3'].includes(saved.get('format'))) form.elements.format.value = 'v2';
  const h = Number(saved.get('h'));
  const w = Number(saved.get('w'));
  if (o.isValidGeometry(h, w)) selected = { h, w };
}
function remember() {
  const state = new URLSearchParams();
  for (const name of FIELDS) if (form.elements[name].value !== '') state.set(name, form.elements[name].value);
  state.set('h', selected.h);
  state.set('w', selected.w);
  try { history.replaceState(null, '', `#${state}`); } catch { /* opened from a file */ }
}
function number(name, label, optional = false) {
  const text = form.elements[name].value.trim();
  if (text === '' && optional) return null;
  const value = Number(text);
  if (text === '' || !Number.isFinite(value) || value <= 0) throw new RangeError(`${label} must be a positive number.`);
  return value;
}
const percent = (share) => (share >= 0.01 ? `${Number((share * 100).toPrecision(3))}\u00a0%` : share >= 1e-5 ? `${(share * 100).toPrecision(2)}\u00a0%` : `1 in ${Math.round(1 / share).toLocaleString('en')}`);

function read() {
  const mode = form.elements.mode.value;
  const text = form.elements.value.value.replace(/\s+/g, '');
  const fixedLength = mode === 'binary' ? 0 : number('bits', 'Length', true) ?? 0;
  if (text.length > MAX_BITS) throw new RangeError(`The payload is too long: at most ${MAX_BITS} bits.`);
  if (!Number.isInteger(fixedLength) || fixedLength > MAX_BITS) throw new RangeError(`Length must be a whole number of bits, at most ${MAX_BITS}.`);
  const payload = bitsOf(mode, text, fixedLength);
  if (payload.length > MAX_BITS) throw new RangeError(`This page makes codes up to ${MAX_BITS} bits.`);

  const nozzle = number('nozzle', 'Nozzle');
  const passes = Number(form.elements.passes.value);
  const module = number('module', 'Module', true) ?? 2 * passes * nozzle;
  const materialHeight = number('height', 'Code height', true) ?? 1.5 * nozzle;
  return { payload, twoSided: form.elements.format.value === 'v3', nozzle, passes, module, materialHeight, plate: number('plate', 'Plate'),
    maxWidth: number('maxWidth', 'Max width', true), maxHeight: number('maxHeight', 'Max height', true),
    minCrc: Number(form.elements.minCrc.value) };
}

function shapesFor({ payload, twoSided, module, maxWidth, maxHeight, minCrc }) {
  const n = payload.length;
  const base = Math.max(Math.floor(n * 1.2), n + 4 + 2 * minCrc);
  const limit = n <= o.payloadCapacity(o.COMPACT_MAX, o.COMPACT_MAX) && !larger ? o.COMPACT_MAX : null;
  // What the frame and the quiet zone take, in modules.
  const around = twoSided ? 4 : 3;
  const bound = (mmLimit, taken) => (mmLimit === null ? limit : Math.min(limit ?? Infinity, Math.floor(mmLimit / module + 1e-9) - taken));
  const rows = bound(maxHeight, 3);
  const columns = bound(maxWidth, around);
  if ((rows !== null && rows < 1) || (columns !== null && columns < 1)) return [];
  return o.candidates(n, { maximumCapacity: larger ? base * 2 + 8 : base, maximumRows: rows, maximumColumns: columns })
    .filter(({ h, w }) => o.crcWidth(h) >= minCrc && (!twoSided || o.isValidTwoSidedGeometry(h, w)))
    .sort((a, b) => (a.h + 3) * (a.w + around) - (b.h + 3) * (b.w + around) || b.h - a.h)
    .slice(0, 80);
}

/** The longest payload the shape holds, and how much of it this payload leaves unused. */
function capacity(n, { h, w }) {
  const most = o.payloadCapacity(h, w);
  return `Up to ${most} bits` + (most > n ? `, ${most - n} spare` : '');
}

/** Valid patterns over possible patterns: 2^payload values of this length among 2^(data region + CRC). */
const randomPass = (n, { h, w }) => 2 ** (n - (h * w - 1));

/** What a scanner makes of the code from behind. */
function fromBehind(code) {
  if (code.twoSided) return 'the same payload';
  const other = o.mirrorPayload(code);
  return other === null ? 'not read' : `another payload: ${other || 'empty'}`;
}

/** How the picture lies: turned over, as if seen from behind, and turned on the screen. The files stay the front, upright. */
let angle = 0;
function pose() {
  const flipped = $('flip').checked;
  const { classList, style } = $('preview');
  style.setProperty('--flip', flipped ? '180deg' : '0deg');
  style.setProperty('--turn', `${angle}deg`);
  classList.toggle('quarter', angle % 180 !== 0);
  // The flip comes after the turn, so a picture turned over turns the other way.
  const turned = (((flipped ? -angle : angle) % 360) + 360) % 360;
  $('side').textContent = (flipped ? 'From behind, as in a mirror' : 'Front') + ({ 90: ', turned 90° right', 180: ', upside down', 270: ', turned 90° left' }[turned] ?? '');
}
function flip(on) { $('flip').checked = on; pose(); }
/** Turns the picture by a quarter as it looks on the screen: 1 is right, -1 left. */
function turn(way) { angle += ($('flip').checked ? -90 : 90) * way; pose(); }

function render() {
  const v3 = form.elements.format.value === 'v3';
  $('v2Hint').hidden = v3;
  $('v3Hint').hidden = !v3;
  let settings;
  let shapes;
  try {
    settings = read();
    shapes = shapesFor(settings);
    if (!shapes.length) throw new RangeError('No shape meets these limits. Relax the size, the checksum or the module.');
    $('error').hidden = true;
  } catch (problem) {
    $('error').textContent = problem.message;
    $('error').hidden = false;
    for (const id of ['stl', 'backing', 'svg', 'png']) $(id).disabled = true;
    current = null;
    return;
  }
  const geometry = shapes.find((s) => s.h === selected.h && s.w === selected.w) ?? shapes[0];
  selected = geometry;
  const { payload, twoSided, module, materialHeight, plate, nozzle, passes } = settings;
  const code = o.encode(payload, geometry.h, geometry.w, { twoSided });
  current = { code, module, materialHeight, plate };
  for (const id of ['stl', 'backing', 'svg', 'png']) $(id).disabled = false;

  $('canonical').textContent = `${payload} (${payload.length} ${payload.length === 1 ? 'bit' : 'bits'})`;
  const printed = module / 2 / nozzle;
  $('printHint').textContent = `Thinnest line M/2 = ${mm(module / 2)} mm, ${mm(printed)} passes. Module M = ${mm(module)} mm, code height ${mm(materialHeight)} mm.`
    + (printed + 1e-9 < passes ? ` Below the ${passes} passes you asked for: raise M to ${mm(2 * passes * nozzle)} mm.` : '');

  const size = o.physicalSize(geometry.h, geometry.w, module, { twoSided });
  $('preview').innerHTML = o.svg(code, { module, debug: $('debug').checked, quietZone: $('showQuiet').checked });
  const box = $('preview').firstElementChild.viewBox.baseVal;
  $('preview').style.setProperty('--ratio', box.width / box.height);
  $('legend').hidden = !$('debug').checked;
  $('dims').replaceChildren(`${mm(size.width)} × ${mm(size.height)} mm`, Object.assign(document.createElement('small'), { textContent: `${mm(size.quietWidth)} × ${mm(size.quietHeight)} mm with the quiet zone` }));
  const facts = [
    ['Shape', `${geometry.h} rows × ${geometry.w} columns`],
    ['Payload / terminator / padding', `${payload.length} / 1 / ${code.padding.length} bits`],
    ['Checksum', `CRC-${code.crc.length} 0x${o.FULL_POLYNOMIALS[code.crc.length].toString(16).toUpperCase()}`],
    ['From behind or in a mirror', fromBehind(code)],
    ['Encoded', `${code.dataRegion} ${code.crc}`],
  ];
  $('facts').replaceChildren(...facts.flatMap(([term, text]) => [Object.assign(document.createElement('dt'), { textContent: term }), Object.assign(document.createElement('dd'), { textContent: text })]));

  $('shapes').replaceChildren(...shapes.map((shape) => {
    const s = o.physicalSize(shape.h, shape.w, module, { twoSided });
    const label = document.createElement('label');
    const input = Object.assign(document.createElement('input'), { type: 'radio', name: 'shape', value: `${shape.h}x${shape.w}`, checked: shape === geometry });
    const card = document.createElement('span');
    card.innerHTML = o.svg(o.encode(payload, shape.h, shape.w, { twoSided }), { module, quietZone: true });
    card.append(Object.assign(document.createElement('b'), { textContent: `${shape.h} × ${shape.w}` }),
      Object.assign(document.createElement('span'), { textContent: `${mm(s.quietWidth)} × ${mm(s.quietHeight)}\u00a0mm`, style: 'all:unset' }),
      Object.assign(document.createElement('span'), { textContent: capacity(payload.length, shape), style: 'all:unset' }),
      Object.assign(document.createElement('span'), { textContent: `CRC-${o.crcWidth(shape.h)}, random pass ${percent(randomPass(payload.length, shape))}`, style: 'all:unset' }));
    label.append(input, card);
    return label;
  }));
  $('more').textContent = larger ? 'Show fewer shapes' : 'Show larger shapes';
  remember();
}

function save(data, type, extension, suffix = '') {
  const url = URL.createObjectURL(new Blob([data], { type }));
  const link = Object.assign(document.createElement('a'), { href: url, download: `open3dpc-${current.code.h}x${current.code.w}${current.code.twoSided ? '-v3' : ''}${suffix}.${extension}` });
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}
const exportOptions = () => ({ module: current.module, quietZone: $('showQuiet').checked });

$('stl').addEventListener('click', () => save(o.stl(current.code, current), 'model/stl', 'stl'));
$('backing').addEventListener('click', () => save(o.backingStl(current.code, current), 'model/stl', 'stl', '-backing'));
$('svg').addEventListener('click', () => save(o.svg(current.code, exportOptions()), 'image/svg+xml', 'svg'));
$('png').addEventListener('click', () => {
  const { width, height, pixels } = o.raster(current.code, { scale: 40, quietZone: $('showQuiet').checked });
  const canvas = Object.assign(document.createElement('canvas'), { width, height });
  const image = new ImageData(width, height);
  pixels.forEach((value, i) => image.data.set([value, value, value, 255], i * 4));
  canvas.getContext('2d').putImageData(image, 0, 0);
  canvas.toBlob((blob) => save(blob, 'image/png', 'png'));
});
$('more').addEventListener('click', () => { larger = !larger; render(); });
for (const id of ['debug', 'showQuiet']) $(id).addEventListener('change', render);
$('flip').addEventListener('change', pose);
$('turnLeft').addEventListener('click', () => turn(-1));
$('turnRight').addEventListener('click', () => turn(1));
form.addEventListener('submit', (event) => event.preventDefault());
form.addEventListener('input', (event) => {
  if (event.target.name === 'shape') {
    const [h, w] = event.target.value.split('x').map(Number);
    selected = { h, w };
    const focus = event.target.value;
    render();
    $('shapes').querySelector(`[value="${focus}"]`)?.focus();
    return;
  }
  // V3 opens from behind: the side that sets it apart, ready to scan.
  if (event.target.name === 'format') flip(event.target.value === 'v3');
  if (event.target.name === 'mode') convert(event.target.value);
  labels();
  render();
});
/** The number a decimal or hex value stands for, or a reason. */
function numberOf(mode, text) {
  if (mode === 'hex') {
    const digits = text.replace(/^0x/i, '');
    if (!/^[0-9a-f]+$/i.test(digits)) throw new TypeError('Hex is one or more digits 0–9 and A–F.');
    return BigInt(`0x${digits}`);
  }
  if (!/^\d+$/.test(text)) throw new TypeError('A decimal number is digits 0–9 only.');
  return BigInt(text);
}
/** The length a number takes when none is typed: the bits it needs, at least AUTO_BITS. */
const autoLength = (number) => Math.max(AUTO_BITS, number.toString(2).length);
/**
 * The payload bits of a value typed in one of the three forms. A decimal or hex value is a number, padded to the
 * typed length, or with none to its automatic length.
 */
function bitsOf(mode, text, fixedLength) {
  if (mode === 'binary') {
    if (!/^[01]+$/.test(text)) throw new TypeError('Bits are one or more 0 and 1.');
    return text;
  }
  const number = numberOf(mode, text);
  const bits = number.toString(2);
  const width = fixedLength || autoLength(number);
  if (bits.length > width) throw new RangeError(`${mode === 'hex' ? `0x${number.toString(16).toUpperCase()}` : number} needs ${bits.length} bits; the length is ${width}. Clear the length to let it grow.`);
  return bits.padStart(width, '0');
}
/** Switching between decimal, hex and bits keeps the payload: the value is rewritten in the other form. */
function convert(mode) {
  const field = form.elements.value;
  const text = field.value.replace(/\s+/g, '');
  const from = shownMode;
  shownMode = mode;
  if (from === mode || text === '') return;
  try {
    const bits = bitsOf(from, text, from === 'binary' ? 0 : Number(form.elements.bits.value) || 0);
    if (mode === 'binary') field.value = bits;
    else {
      const value = BigInt(`0b${bits}`);
      field.value = mode === 'hex' ? value.toString(16).toUpperCase() : value.toString();
      // The length is part of the payload: it stays automatic only while that gives the same bits.
      if (bits.length !== autoLength(value)) form.elements.bits.value = bits.length;
    }
  } catch { /* a value that does not read stays as typed, and the page says why */ }
}
function labels() {
  const mode = form.elements.mode.value;
  $('valueLabel').textContent = { integer: 'Decimal', hex: 'Hex', binary: 'Bits' }[mode];
  form.elements.value.inputMode = mode === 'hex' ? 'text' : 'numeric';
  $('lengthField').hidden = mode === 'binary';
  // An empty length is automatic: the field shows the length the value gets, and ✕ brings that back.
  const length = form.elements.bits;
  const typed = length.value !== '';
  $('lengthClear').hidden = !typed;
  $('lengthLabel').textContent = typed ? 'Length, bits' : 'Length, bits · auto';
  let automatic = String(AUTO_BITS);
  try { automatic = String(autoLength(numberOf(mode, form.elements.value.value.replace(/\s+/g, '')))); } catch { /* the error says why */ }
  length.placeholder = automatic;
}
$('lengthClear').addEventListener('click', () => {
  form.elements.bits.value = '';
  form.elements.bits.focus();
  labels();
  render();
});
window.addEventListener('hashchange', () => { restore(); flip(form.elements.format.value === 'v3'); shownMode = form.elements.mode.value; labels(); render(); });
restore();
flip(form.elements.format.value === 'v3');
shownMode = form.elements.mode.value;
labels();
render();
