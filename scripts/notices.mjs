// Writes the license files of the package into the staging folder (scripts\win-package.cmd runs it on Windows):
//
//   LICENSE.txt                the license of ImapKit Desktop, also shown by the installer, pointing to the notices
//   THIRD-PARTY-NOTICES.txt    the license texts of everything that ships with it: Node.js (with the libraries built
//                              into node.exe), nlohmann/json and the WebView2 loader compiled into the exe, and every
//                              npm package of the sidecar
//
//   node scripts/notices.mjs <staging folder> <Node.js version, e.g. v24.22.1> <CMake build folder>
//
// For Linux (scripts/linux-package.sh) only THIRD-PARTY-NOTICES.txt, in Unix line ends: Node.js, the Rust crates
// built into the app (from `cargo metadata` and `cargo tree` in <cargo folder>) and the npm packages of the sidecar.
// GTK, libadwaita and WebKitGTK come from the system, they are not shipped.
//
//   node scripts/notices.mjs <staging folder> <Node.js version> <build folder> linux <cargo folder> <sidecar folder>
//
// The Mac app (scripts/mac-build.sh) has no compiled-in libraries, only Node.js and the npm packages; it gets
// THIRD-PARTY-NOTICES.txt in the bundle's Resources, which Help > Third-party notices opens, in Unix line ends. The
// third argument is the LICENSE of the Node.js release, which scripts/fetch-node.sh keeps next to the binary:
//
//   node scripts/notices.mjs <Resources folder> <Node.js version> <Node.js LICENSE file> mac

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const [staging, nodeVersion, buildDir, platform, cargoDir, sidecarDir] = process.argv.slice(2);
if (!staging || !nodeVersion || !buildDir) {
    console.error('usage: node scripts/notices.mjs <staging folder> <Node.js version> <build folder>');
    process.exit(1);
}

const LICENSE_FILE = /^(licen[cs]e|copying|notice)(\.|-|$)/i;

// standard texts for packages that name their license in package.json without shipping the file
const TEMPLATES = {
    MIT: holder =>
        `Copyright (c) ${holder}\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:\n\nThe above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.\n\nTHE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.`,
    ISC: holder =>
        `Copyright (c) ${holder}\n\nPermission to use, copy, modify, and/or distribute this software for any purpose with or without fee is hereby granted, provided that the above copyright notice and this permission notice appear in all copies.\n\nTHE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.`
};

const read = file => fs.readFileSync(file, 'utf8').replace(/\r\n/g, '\n').trim();

function section(title, text) {
    return `${'='.repeat(100)}\n${title}\n${'='.repeat(100)}\n\n${text}\n\n`;
}

// the license of Node.js at the bundled version, it covers V8, OpenSSL, ICU, libuv and the rest of node.exe
async function nodeLicense() {
    if (platform === 'mac') {
        return read(buildDir);
    }
    const cache = path.join(buildDir, `node-${nodeVersion}-LICENSE.txt`);
    if (!fs.existsSync(cache)) {
        const res = await fetch(`https://raw.githubusercontent.com/nodejs/node/${nodeVersion}/LICENSE`);
        if (!res.ok) {
            throw new Error(`The Node.js ${nodeVersion} license could not be downloaded: ${res.status}`);
        }
        fs.writeFileSync(cache, await res.text());
    }
    return read(cache);
}

// every package folder under node_modules, scoped and nested ones too
function packages(dir) {
    const found = [];
    if (!fs.existsSync(dir)) {
        return found;
    }
    for (const name of fs.readdirSync(dir)) {
        const folder = path.join(dir, name);
        if (name.startsWith('@')) {
            found.push(...packages(folder));
        } else if (fs.existsSync(path.join(folder, 'package.json'))) {
            found.push(folder, ...packages(path.join(folder, 'node_modules')));
        }
    }
    return found;
}

// the license text of a package folder: its license files, or the standard text of its license
function licenseText(folder, name, license, holder) {
    // a choice like "(MIT OR EUPL-1.1+)" is taken as its first license, the files of the others are left out
    const others = license
        .replace(/[()]/g, '')
        .split(/\s+OR\s+|\//)
        .slice(1)
        .map(other => other.replace(/[-+].*$/, '').toLowerCase());
    const files = fs
        .readdirSync(folder)
        .filter(file => LICENSE_FILE.test(file) && fs.statSync(path.join(folder, file)).isFile())
        .filter(file => !others.some(other => file.toLowerCase().includes(other)))
        .sort();
    let text = files.map(file => read(path.join(folder, file))).join('\n\n');
    if (!text) {
        const first = license
            .replace(/[()]/g, '')
            .split(/\s+OR\s+|\//)[0]
            .trim();
        const template = TEMPLATES[first];
        if (!template) {
            throw new Error(`${name} has no license file and no template for ${license}`);
        }
        text = template(holder || `the ${name} authors`);
    }
    return text;
}

function packageNotice(folder) {
    const pkg = JSON.parse(fs.readFileSync(path.join(folder, 'package.json'), 'utf8'));
    const license = typeof pkg.license === 'string' ? pkg.license : JSON.stringify(pkg.license || pkg.licenses || 'unknown');
    const author = typeof pkg.author === 'string' ? pkg.author : pkg.author && pkg.author.name;
    const text = licenseText(folder, pkg.name, license, author);
    return { name: pkg.name, title: `${pkg.name} ${pkg.version} (${license.replace(/^\((.*)\)$/, '$1')})`, text };
}

// the Rust crates linked into the app: those `cargo tree -e normal` lists, found in `cargo metadata`
function crateNotices(dir) {
    const metadata = JSON.parse(fs.readFileSync(path.join(dir, 'metadata.json'), 'utf8'));
    const linked = new Set(
        read(path.join(dir, 'tree.txt'))
            .split('\n')
            .map(line => line.trim().split(' ').slice(0, 2).join(' '))
            .filter(Boolean)
    );
    return metadata.packages
        .filter(pkg => linked.has(`${pkg.name} v${pkg.version}`) && pkg.source)
        .map(pkg => ({
            name: pkg.name,
            title: `${pkg.name} ${pkg.version} (${pkg.license || 'unknown'})`,
            text: licenseText(path.dirname(pkg.manifest_path), pkg.name, pkg.license || 'unknown', (pkg.authors || [])[0])
        }))
        .sort((a, b) => a.name.localeCompare(b.name));
}

if (platform === 'linux') {
    const npm = packages(path.join(sidecarDir, 'node_modules'))
        .map(packageNotice)
        .sort((a, b) => a.name.localeCompare(b.name));
    const crates = crateNotices(cargoDir);
    let notices =
        'ImapKit Desktop includes the following third-party software. Their licenses are reproduced here as they require.\n\n' +
        section(`Node.js ${nodeVersion} (lib/imapkit-desktop/node), with the libraries built into it`, await nodeLicense());
    for (const entry of crates) {
        notices += section(`${entry.title}, built into bin/imapkit-desktop`, entry.text);
    }
    for (const entry of npm) {
        notices += section(`${entry.title}, in lib/imapkit-desktop/sidecar/node_modules`, entry.text);
    }
    fs.mkdirSync(staging, { recursive: true });
    fs.writeFileSync(path.join(staging, 'THIRD-PARTY-NOTICES.txt'), notices);
    console.log(`THIRD-PARTY-NOTICES.txt with Node.js, ${crates.length} Rust crates and ${npm.length} npm packages`);
    process.exit(0);
}

if (platform === 'mac') {
    const npm = packages(path.join(staging, 'sidecar', 'node_modules'))
        .map(packageNotice)
        .sort((a, b) => a.name.localeCompare(b.name));
    let notices =
        'ImapKit Desktop includes the following third-party software. Their licenses are reproduced here as they require.\n\n' +
        section(`Node.js ${nodeVersion} (Resources/node/node), with the libraries built into it`, await nodeLicense());
    for (const entry of npm) {
        notices += section(`${entry.title}, in Resources/sidecar/node_modules`, entry.text);
    }
    fs.writeFileSync(path.join(staging, 'THIRD-PARTY-NOTICES.txt'), notices);
    console.log(`THIRD-PARTY-NOTICES.txt with Node.js and ${npm.length} npm packages`);
    process.exit(0);
}

function webview2Dir() {
    const name = fs.readdirSync(buildDir).find(entry => entry.startsWith('webview2-') && fs.statSync(path.join(buildDir, entry)).isDirectory());
    if (!name) {
        throw new Error('The WebView2 SDK is not in ' + buildDir + ', build the app first');
    }
    return path.join(buildDir, name);
}

const webview2 = webview2Dir();
const npm = packages(path.join(staging, 'sidecar', 'node_modules'))
    .map(packageNotice)
    .sort((a, b) => a.name.localeCompare(b.name));

let notices =
    'ImapKit Desktop includes the following third-party software. Their licenses are reproduced here as they require.\n\n' +
    section(`Node.js ${nodeVersion} (node\\node.exe), with the libraries built into it`, await nodeLicense()) +
    section('JSON for Modern C++ (nlohmann/json), compiled into ImapKitDesktop.exe', read(path.join(buildDir, '_deps', 'json-src', 'LICENSE.MIT'))) +
    section(
        `Microsoft Edge WebView2 SDK loader (${path.basename(webview2)}), compiled into ImapKitDesktop.exe`,
        read(path.join(webview2, 'LICENSE.txt')) + '\n\n' + read(path.join(webview2, 'NOTICE.txt'))
    );
for (const entry of npm) {
    notices += section(`${entry.title}, in sidecar\\node_modules`, entry.text);
}
fs.writeFileSync(path.join(staging, 'THIRD-PARTY-NOTICES.txt'), notices.replace(/\n/g, '\r\n'));

const license =
    read(path.join(root, 'LICENSE')) +
    '\n\nImapKit Desktop includes third-party software: Node.js, nlohmann/json, the Microsoft WebView2 loader and the npm ' +
    'packages of its sidecar, each under its own permissive license. Their license texts are in THIRD-PARTY-NOTICES.txt ' +
    'in the installation folder, and Help > Third-Party Notices opens it.\n';
fs.writeFileSync(path.join(staging, 'LICENSE.txt'), license.replace(/\n/g, '\r\n'));

console.log(`THIRD-PARTY-NOTICES.txt with Node.js, nlohmann/json, WebView2 and ${npm.length} npm packages`);
