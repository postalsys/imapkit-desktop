// The OAuth section's data (src/oauth-view.js)
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { oauthView, decisionOf, NEXT_OUTCOMES } from '../src/oauth-view.js';

describe('oauthView', () => {
    it('is empty while the provider is off', () => {
        const view = oauthView({ running: false, clients: [], decisions: [], tokens: [] });
        assert.equal(view.running, false);
        assert.deepEqual(view.tokens, []);
        assert.equal(view.outcomes, NEXT_OUTCOMES);
    });

    it('words the queued outcomes', () => {
        const view = oauthView({
            running: true,
            decisions: [
                { id: 1, decision: 'deny' },
                { id: 2, decision: { error: 'server_error' } },
                { id: 3, decision: 'wrong-iss' }
            ]
        });
        assert.deepEqual(view.queued, ['Deny it (access_denied)', 'Fail with server_error', 'Allow, but redirect with a wrong iss']);
    });

    it('describes the tokens with their state', () => {
        const tokens = [
            {
                type: 'access',
                token: 'a',
                user: 'alice',
                client: 'imapkit',
                scope: 'openid mail',
                expiresAt: '2026-12-07T10:00:00.000Z',
                expired: false,
                revoked: false
            },
            { type: 'refresh', token: 'r', user: 'alice', client: 'imapkit', scope: '', expiresAt: null, expired: false, revoked: true },
            { type: 'access', token: 'b', user: 'bob', client: 'app', scope: 'mail', expiresAt: '2026-12-07T09:00:00.000Z', expired: true, revoked: false }
        ];
        const view = oauthView({ running: true, tokens });
        assert.deepEqual(
            view.tokens.map(token => [token.title, token.detail, token.state]),
            [
                ['Access token of alice', 'Client imapkit, openid mail', 'valid'],
                ['Refresh token of alice', 'Client imapkit', 'revoked'],
                ['Access token of bob', 'Client app, mail', 'expired']
            ]
        );
    });

    it('turns an outcome value into the decision the provider takes', () => {
        assert.equal(decisionOf('deny'), 'deny');
        assert.deepEqual(decisionOf('error:invalid_scope'), { error: 'invalid_scope' });
    });
});
