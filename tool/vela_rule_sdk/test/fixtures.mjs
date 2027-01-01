import { mkdtempSync, rmSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { main } from '../cli.mjs';

export const base = 'https://anime.example.test';
export const flat = {
  name: 'Synthetic', version: '2.0', baseUrl: base,
  searchURL: '/find?name=@keyword&page={page}', searchList: '//li', searchName: './/a/text()', searchResult: './a/@href',
  chapterRoads: '//ul', chapterResult: './li/a',
};
export const api = {
  name: 'API', baseUrl: base, searchMode: 'api', chapterMode: 'api',
  searchApiConfig: { request: { url: '/search', query: { q: '{{ keyword }}' } }, listPath: '$.items', namePath: 'name', sourcePath: 'path' },
  chapterApiConfig: { request: { url: '@url' }, episodesPath: 'episodes', episodeNamePath: 'name', episodeUrlPath: 'url' },
};
export function workspace(t) {
  const dir = mkdtempSync(fileURLToPath(new URL('./.case-', import.meta.url)));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return {
    path: name => join(dir, name),
    read: name => readFileSync(join(dir, name), 'utf8'),
    put(name, data) {
      const file = join(dir, name);
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(file, typeof data === 'string' ? data : JSON.stringify(data));
      return file;
    },
  };
}
export async function command(...args) {
  let out = '', err = '';
  const code = await main(args, text => { out += text; }, text => { err += text; });
  return { out, err, code };
}
