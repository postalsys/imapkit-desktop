// The server's state for the shells: state and the line under it in every status, the sidebar counts
import { describe, it, before, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { freePort, startSidecar } from './helpers.js';

describe('state and counts', () => {
    let dataDir;
    let sidecar;
    let port;

    before(async () => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-'));
        port = await freePort();
        fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify({ imapPort: port, imapsPort: 0, smtpPort: 0 }));
        // as the shells start it: the servers start right away
        sidecar = startSidecar(dataDir, { autostart: true });
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('is starting or running from the first answer on, never stopped', async () => {
        const hello = await sidecar.call('hello');
        assert.ok(['starting', 'running'].includes(hello.status.state), hello.status.state);
        assert.deepEqual(hello.counts, { openSessions: 0, outboxUnread: 0 });
        const running = await sidecar.waitFor(event => event.event === 'status' && event.data.state === 'running');
        assert.equal(running.data.detail, `IMAP 127.0.0.1:${port}`);
    });

    it('counts an open session, and stops counting it when it closes', async () => {
        const socket = net.connect(port, '127.0.0.1');
        await sidecar.waitFor(event => event.event === 'counts' && event.data.openSessions === 1);
        socket.end('a LOGOUT\r\n');
        await sidecar.waitFor(event => event.event === 'counts' && event.data.openSessions === 0);
        assert.deepEqual(await sidecar.call('counts'), { openSessions: 0, outboxUnread: 0 });
    });

    it('says it does not listen once stopped, and why a start failed', async () => {
        assert.deepEqual((({ state, detail }) => ({ state, detail }))(await sidecar.call('stop')), { state: 'stopped', detail: 'Not listening' });
        const blocker = net.createServer().listen(0, '127.0.0.1');
        await new Promise(resolve => blocker.once('listening', resolve));
        await assert.rejects(sidecar.call('start', { config: { imapPort: blocker.address().port, imapsPort: 0, smtpPort: 0 } }));
        const status = await sidecar.call('status');
        assert.equal(status.state, 'failed');
        assert.match(status.detail, /EADDRINUSE/);
        blocker.close();
    });
});
