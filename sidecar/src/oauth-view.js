// The OAuth section of the shells: the choices of a sign-in's outcome with their words, the queued outcomes and the
// issued tokens, the same in every shell. Dates stay ISO strings, each shell writes them in the user's locale.

// the outcome of the next sign-in only, queued with Queue. error: values are OAuth errors
export const NEXT_OUTCOMES = [
    { value: 'deny', label: 'Deny it (access_denied)' },
    { value: 'approve', label: 'Allow it without asking' },
    { value: 'prompt', label: 'Show the consent page' },
    { value: 'error:temporarily_unavailable', label: 'Fail with temporarily_unavailable' },
    { value: 'error:server_error', label: 'Fail with server_error' },
    { value: 'error:invalid_scope', label: 'Fail with invalid_scope' },
    { value: 'wrong-state', label: 'Allow, but redirect with a wrong state' },
    { value: 'wrong-iss', label: 'Allow, but redirect with a wrong iss' },
    { value: 'no-redirect', label: 'Never redirect (the client times out)' }
];

// what a sign-in of one client does
export const CLIENT_CONSENTS = [
    { value: 'default', label: 'As set for every sign-in' },
    { value: 'prompt', label: 'Ask' },
    { value: 'approve', label: 'Always allow' },
    { value: 'deny', label: 'Always deny' }
];

/**
 * The decision of the oauthQueue method for an outcome value
 *
 * @param {String} value One of NEXT_OUTCOMES
 * @return {String|Object}
 */
export const decisionOf = value => (value.startsWith('error:') ? { error: value.slice(6) } : value);

// the words of a queued item of the provider, `{ id, decision }`, the decision a value or `{ error }`
function decisionLabel(item) {
    const decision = item && typeof item === 'object' && 'decision' in item ? item.decision : item;
    const value = decision && typeof decision === 'object' ? 'error:' + decision.error : decision;
    const known = NEXT_OUTCOMES.find(outcome => outcome.value === value);
    return known ? known.label : String(value);
}

/**
 * @param {Object} state The oauthState of the server
 * @return {Object} `{ running, issuer, outcomes, consents, queued: [label], tokens: [{ token, title, detail, state, expiresAt, type, user, client }] }`
 */
export function oauthView(state) {
    const tokens = (state.tokens || []).map(token => ({
        token: token.token,
        type: token.type,
        user: token.user,
        client: token.client,
        title: (token.type === 'refresh' ? 'Refresh token' : 'Access token') + ' of ' + token.user,
        detail: 'Client ' + token.client + (token.scope ? ', ' + token.scope : ''),
        state: token.revoked ? 'revoked' : token.expired ? 'expired' : 'valid',
        expiresAt: token.expiresAt
    }));
    return {
        running: !!state.running,
        issuer: state.issuer || null,
        outcomes: NEXT_OUTCOMES,
        consents: CLIENT_CONSENTS,
        queued: (state.decisions || []).map(decisionLabel),
        tokens
    };
}
