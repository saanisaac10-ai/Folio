// Rebuilds web/tailwind.css. Usage: node tools/css.mjs <a project that has tailwindcss 4 installed>
import { createRequire } from 'node:module'; import fs from 'node:fs'; import path from 'node:path'; import { pathToFileURL } from 'node:url';
const req = createRequire(path.resolve(process.argv[2], 'package.json'));
const { compile, optimize } = await import(pathToFileURL(req.resolve('@tailwindcss/node')).href);
const { Scanner } = req('@tailwindcss/oxide');
const web = path.resolve(import.meta.dirname, '../web');
const c = await compile(fs.readFileSync(web + '/input.css', 'utf8').replace('"tailwindcss"', JSON.stringify(req.resolve('tailwindcss/index.css'))), { base: web, onDependency() {} });
const css = optimize(c.build(new Scanner({ sources: [{ base: web, pattern: 'index.html', negated: false }] }).scan()), { minify: true }).code;
fs.writeFileSync(web + '/tailwind.css', css); console.log('css', css.length);
