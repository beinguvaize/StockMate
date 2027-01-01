import { expect, it } from 'vitest';
import { sentence } from './queueWords';

it.each([
  ['The plan has no bills left.', 'The plan has no bills left.'],
  ['NEGATIVE_STOCK_BLOCKED: Not enough stock. ', 'Not enough stock.'],
  ['there is no internet', 'there is no internet.'],
  ['Already paid?', 'Already paid?'],
])('a server reason ends with one full stop: %s', (text, want) => expect(sentence(text)).toBe(want));
