// The conformance vectors of v3. `node test/vectors-v3.js` rewrites spec/vectors/v3.json.
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { bitsFromInteger, darkGrid, decode, encode, isValidTwoSidedGeometry, physicalSize } from '../open3dpc.js';

export const path = fileURLToPath(new URL('../../spec/vectors/v3.json', import.meta.url));
const v2 = JSON.parse(readFileSync(new URL('../../spec/vectors/v2.json', import.meta.url)));
const quarter = (rows) => Array.from(rows[0], (_, c) => rows.map((row) => row[c]).reverse().join(''));
const mirror = (rows) => rows.map((row) => [...row].reverse().join(''));

/** Numbers of 14 and 18 bits on 4 × 6 and 5 × 5, two shapes a sticker is printed in; both hold 18 bits at most. */
const numbers = [[4, 6], [5, 5]].flatMap(([h, w]) => [[1, 14], [9999, 14], [1, 18], [100000, 18]].map(([number, length]) =>
  ({ id: `h${h}w${w}-number-${number}-bits${length}`, h, w, payload: bitsFromInteger(number, length) })));

export function document() {
  const codes = [...v2.vectors.filter(({ h, w }) => isValidTwoSidedGeometry(h, w)), ...numbers];
  const vectors = codes.map(({ id, h, w, payload }) => {
    const code = encode(payload, h, w, { twoSided: true });
    const { width, height } = physicalSize(h, w, undefined, code);
    return { id, h, w, payload, matrixRows: code.rows, physicalDimensionsMm: [width, height].map((v) => Number(v.toFixed(4))),
      halfModuleRows: darkGrid(code).map((row) => row.join('')) };
  });
  const observations = [];
  for (const { id, h, w, payload, matrixRows } of vectors) for (const mirrored of [false, true]) {
    let rows = mirrored ? mirror(matrixRows) : matrixRows;
    for (let turn = 0; turn < 4; turn++, rows = quarter(rows))
      observations.push({ id: `${id}-${mirrored ? 'behind' : 'front'}-${turn * 90}`, rows, thick: turn % 2 ? 'ends' : 'sides', payload, h, w, twoSided: true, mirrored });
  }
  for (const { id, h, w, payload, matrixRows } of codes.slice(0, 4)) observations.push({ id: `${id}-ordinary`, rows: matrixRows, thick: null, payload, h, w, twoSided: false, mirrored: false });
  const row = v2.vectors.find(({ h }) => h === 1).matrixRows;
  // The number 9999 on 4 × 6, the example of README.md, is one of the ordinary codes whose mirror image passes the CRC.
  const passing = mirror(encode('10011100001111', 4, 6).rows);
  observations.push({ id: 'ordinary-behind-passes-by-chance', rows: passing, thick: null, ...decode(passing) });
  const known = encode('01000010010010', 4, 6).rows;
  const flipped = known.map((r, i) => (i === 1 ? (r[0] === '1' ? '0' : '1') + r.slice(1) : r));
  const rejected = [
    { id: 'one-row', rows: row, thick: 'sides', reason: 'invalid_geometry' },
    { id: 'one-row-turned', rows: quarter(row), thick: 'ends', reason: 'invalid_geometry' },
    { id: 'thick-sides-of-another-code', rows: known, thick: 'ends', reason: 'crc_mismatch' },
    { id: 'behind-without-thick-sides', rows: mirror(known), thick: null, reason: 'crc_mismatch' },
    { id: 'flipped-cell-front', rows: flipped, thick: 'sides', reason: 'crc_mismatch' },
    { id: 'flipped-cell-behind', rows: mirror(flipped), thick: 'sides', reason: 'crc_mismatch' },
    { id: 'blank', rows: ['O00000', '000000', '000000', '000000'], thick: 'sides', reason: 'empty_data_region' },
    { id: 'no-feature', rows: ['000000', '000000', '000000', '000001'], thick: 'sides', reason: 'invalid_orientation' },
  ];
  return { format: 'open3dpc', version: 3, extends: 'v2.json', vectors, observations, rejected };
}
/** One case a line: the file is read by people too. */
export const text = () => {
  const { vectors, observations, rejected, ...head } = document();
  const list = (items) => `[\n${items.map((item) => `  ${JSON.stringify(item)}`).join(',\n')}\n ]`;
  return `{\n${Object.entries(head).map(([k, v]) => ` "${k}": ${JSON.stringify(v)},`).join('\n')}\n "vectors": ${list(vectors)},\n "observations": ${list(observations)},\n "rejected": ${list(rejected)}\n}\n`;
};
if (process.argv[1] === fileURLToPath(import.meta.url)) writeFileSync(path, text());
