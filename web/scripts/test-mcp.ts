// Checks the MCP server for AI apps end to end: OAuth (registration, the
// consent page, PKCE, refresh rotation and reuse), /mcp's tools and their
// access rules, and relaying a call to a Mac's long poll.
// `bun scripts/test-mcp.ts`
import { createHash, randomBytes } from "node:crypto";

import { check, finish, mutate, query, withServer } from "./harness";

type Json = Record<string, unknown>;

const pkce = () => {
  const verifier = randomBytes(32).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  return { verifier, challenge };
};

await withServer(async ({ base, seeded, database }) => {
  const { ana, ben, dan } = seeded.users;
  const cookie = (session: string) => ({
    cookie: `authjs.session-token=${session}`,
  });
  const redirectUri = "http://localhost:5555/callback";

  console.log("Discovery");
  const resource = (await (
    await fetch(`${base}/.well-known/oauth-protected-resource/mcp`)
  ).json()) as Json;
  check(
    "Protected resource metadata names /mcp",
    resource.resource === `${base}/mcp`,
    resource,
  );
  check(
    "and this site as its authorization server",
    JSON.stringify(resource.authorization_servers) === JSON.stringify([base]),
  );
  const rootResource = await fetch(
    `${base}/.well-known/oauth-protected-resource`,
  );
  check("The root form is served too", rootResource.status === 200);
  const metaResponse = await fetch(
    `${base}/.well-known/oauth-authorization-server`,
  );
  const meta = (await metaResponse.json()) as Json;
  check(
    "Authorization server metadata lists the endpoints and S256",
    meta.token_endpoint === `${base}/oauth/token` &&
      meta.registration_endpoint === `${base}/oauth/register` &&
      meta.authorization_endpoint === `${base}/oauth/authorize` &&
      JSON.stringify(meta.code_challenge_methods_supported) === '["S256"]',
    meta,
  );
  check(
    "with CORS",
    metaResponse.headers.get("access-control-allow-origin") === "*",
  );

  const rpc = (
    token: string | null,
    body: unknown,
    extra: Record<string, string> = {},
  ) =>
    fetch(`${base}/mcp`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        ...(token ? { authorization: `Bearer ${token}` } : {}),
        ...extra,
      },
      body: JSON.stringify(body),
    });

  const anonymous = await rpc(null, {
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: {},
  });
  check("/mcp without a token: 401", anonymous.status === 401);
  check(
    "with WWW-Authenticate pointing at the metadata",
    anonymous.headers.get("www-authenticate") ===
      `Bearer resource_metadata="${base}/.well-known/oauth-protected-resource/mcp"`,
    anonymous.headers.get("www-authenticate"),
  );
  const badToken = await rpc("nope", { jsonrpc: "2.0", id: 1, method: "ping" });
  check(
    "A bad token: 401 with invalid_token",
    badToken.status === 401 &&
      (badToken.headers.get("www-authenticate") ?? "").includes(
        'error="invalid_token"',
      ),
  );

  console.log("Registration");
  const register = (body: unknown) =>
    fetch(`${base}/oauth/register`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  const registered = await register({
    client_name: "Claude",
    redirect_uris: [redirectUri],
  });
  const client = (await registered.json()) as Json;
  const clientId = client.client_id as string;
  check("A client registers", registered.status === 201 && !!clientId, client);
  check("as a public client", client.token_endpoint_auth_method === "none");
  check(
    "An http redirect off this computer is refused",
    (
      await register({
        client_name: "x",
        redirect_uris: ["http://evil.example/cb"],
      })
    ).status === 400,
  );
  check(
    "No redirect at all is refused",
    (await register({ client_name: "x" })).status === 400,
  );

  console.log("Consent");
  const authorizeUrl = (params: Record<string, string>) =>
    `${base}/oauth/authorize?${new URLSearchParams(params).toString()}`;
  const good = (challenge: string, state = "s-123") => ({
    client_id: clientId,
    redirect_uri: redirectUri,
    response_type: "code",
    code_challenge: challenge,
    code_challenge_method: "S256",
    state,
    resource: `${base}/mcp`,
  });
  let flow = pkce();
  const signedOut = await fetch(authorizeUrl(good(flow.challenge)), {
    redirect: "manual",
  });
  check(
    "Signed out, it sends you to sign in and back",
    [302, 303, 307].includes(signedOut.status) &&
      (signedOut.headers.get("location") ?? "").includes(
        "/signin?callbackUrl=%2Foauth%2Fauthorize",
      ),
    signedOut.headers.get("location"),
  );
  const page = await fetch(authorizeUrl(good(flow.challenge)), {
    headers: cookie(ana.session),
    redirect: "manual",
  });
  const html = await page.text();
  check(
    "Signed in, it asks to connect Claude",
    page.status === 200 &&
      html.replace(/<!-- -->/g, "").includes("Connect Claude to Hobola"),
    page.status,
  );
  check("and can't be framed", page.headers.get("x-frame-options") === "DENY");
  const signedRequest = /name="request" value="([^"]+)"/.exec(html)?.[1] ?? "";
  check("with a signed request in the form", signedRequest.includes("."));

  const noPkce = await fetch(
    authorizeUrl({ ...good(flow.challenge), code_challenge: "" }),
    { headers: cookie(ana.session), redirect: "manual" },
  );
  const noPkceTo = noPkce.headers.get("location") ?? "";
  check(
    "Without PKCE it returns invalid_request to the app",
    noPkceTo.startsWith(redirectUri) &&
      noPkceTo.includes("error=invalid_request") &&
      noPkceTo.includes("state=s-123"),
    noPkceTo,
  );
  const wrongRedirect = await fetch(
    authorizeUrl({
      ...good(flow.challenge),
      redirect_uri: "https://evil.example/cb",
    }),
    { headers: cookie(ana.session), redirect: "manual" },
  );
  check(
    "A redirect that wasn't registered stays on the page",
    wrongRedirect.status === 200 && !wrongRedirect.headers.get("location"),
  );
  const otherResource = await fetch(
    authorizeUrl({
      ...good(flow.challenge),
      resource: "https://elsewhere.example/mcp",
    }),
    { headers: cookie(ana.session), redirect: "manual" },
  );
  check(
    "Another resource is refused with invalid_target",
    (otherResource.headers.get("location") ?? "").includes(
      "error=invalid_target",
    ),
  );

  const approve = (
    session: string,
    request: string,
    decision: string,
    origin = base,
  ) =>
    fetch(`${base}/api/oauth/approve`, {
      method: "POST",
      headers: {
        ...cookie(session),
        origin,
        "content-type": "application/x-www-form-urlencoded",
      },
      body: new URLSearchParams({ request, decision }).toString(),
      redirect: "manual",
    });
  check(
    "Approval from another site is refused",
    (await approve(ana.session, signedRequest, "allow", "https://evil.example"))
      .status === 403,
  );
  check(
    "Someone else can't post Ana's approval",
    (await approve(ben.session, signedRequest, "allow")).status === 400,
  );
  check(
    "A changed request is refused",
    (await approve(ana.session, signedRequest.replace(/^./, "x"), "allow"))
      .status === 400,
  );
  const cancelled = await approve(ana.session, signedRequest, "deny");
  check(
    "Cancel returns access_denied with the state",
    (cancelled.headers.get("location") ?? "").startsWith(
      `${redirectUri}?error=access_denied&state=s-123`,
    ),
    cancelled.headers.get("location"),
  );

  /** The whole flow for one person: consent, then a code. */
  const authorize = async (session: string, challenge: string) => {
    const page = await (
      await fetch(authorizeUrl(good(challenge)), { headers: cookie(session) })
    ).text();
    const request = /name="request" value="([^"]+)"/.exec(page)?.[1] ?? "";
    const allowed = await approve(session, request, "allow");
    const location = new URL(allowed.headers.get("location") ?? "http://x");
    return {
      code: location.searchParams.get("code") ?? "",
      state: location.searchParams.get("state"),
    };
  };
  const token = (fields: Record<string, string>) =>
    fetch(`${base}/oauth/token`, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(fields).toString(),
    }).then(async (r) => ({
      status: r.status,
      body: (await r.json()) as Json,
    }));
  const exchange = (code: string, verifier: string) =>
    token({
      grant_type: "authorization_code",
      code,
      redirect_uri: redirectUri,
      client_id: clientId,
      code_verifier: verifier,
      resource: `${base}/mcp`,
    });

  console.log("Tokens");
  const first = await authorize(ana.session, flow.challenge);
  check(
    "Allow returns a code with the state",
    !!first.code && first.state === "s-123",
  );
  const wrongVerifier = await exchange(first.code, pkce().verifier);
  check(
    "A wrong verifier: invalid_grant",
    wrongVerifier.body.error === "invalid_grant",
  );
  check(
    "and the code is used up",
    (await exchange(first.code, flow.verifier)).body.error === "invalid_grant",
  );
  flow = pkce();
  const second = await authorize(ana.session, flow.challenge);
  const issued = await exchange(second.code, flow.verifier);
  check(
    "The right verifier gets tokens",
    issued.status === 200 &&
      typeof issued.body.access_token === "string" &&
      issued.body.token_type === "Bearer" &&
      issued.body.expires_in === 3600,
    issued.body,
  );
  check(
    "A code works once",
    (await exchange(second.code, flow.verifier)).body.error === "invalid_grant",
  );

  const refreshed = await token({
    grant_type: "refresh_token",
    refresh_token: issued.body.refresh_token as string,
    client_id: clientId,
  });
  check(
    "A refresh gives a new refresh token",
    refreshed.status === 200 &&
      refreshed.body.refresh_token !== issued.body.refresh_token,
  );
  const reused = await token({
    grant_type: "refresh_token",
    refresh_token: issued.body.refresh_token as string,
    client_id: clientId,
  });
  check(
    "Reusing the old one: invalid_grant",
    reused.body.error === "invalid_grant",
  );
  check(
    "and it ends the connection",
    (
      await rpc(refreshed.body.access_token as string, {
        jsonrpc: "2.0",
        id: 1,
        method: "ping",
      })
    ).status === 401,
  );
  check(
    "including the newest refresh token",
    (
      await token({
        grant_type: "refresh_token",
        refresh_token: refreshed.body.refresh_token as string,
        client_id: clientId,
      })
    ).body.error === "invalid_grant",
  );

  const connect = async (session: string) => {
    const f = pkce();
    const { code } = await authorize(session, f.challenge);
    return (await exchange(code, f.verifier)).body.access_token as string;
  };
  const anaToken = await connect(ana.session);
  const danToken = await connect(dan.session);
  check("Ana and Dan connect", !!anaToken && !!danToken);

  console.log("Connector tokens only work for /mcp");
  check(
    "not for the Mac's routes",
    (
      await fetch(`${base}/api/mac/me`, {
        headers: { authorization: `Bearer ${anaToken}` },
      })
    ).status === 401,
  );
  check(
    "nor the website's API",
    (await query(base, anaToken, "spaces.list")).code === "UNAUTHORIZED",
  );

  console.log("MCP");
  let nextId = 1;
  const call = async (token: string, method: string, params?: unknown) => {
    const response = await rpc(token, {
      jsonrpc: "2.0",
      id: nextId++,
      method,
      params,
    });
    return (await response.json()) as {
      result?: Json;
      error?: { code: number; message: string };
    };
  };
  const tool = async (token: string, name: string, args: Json = {}) => {
    const reply = await call(token, "tools/call", { name, arguments: args });
    const result = reply.result as
      { content?: { text: string }[]; isError?: boolean } | undefined;
    return {
      text: result?.content?.[0]?.text ?? JSON.stringify(reply.error),
      isError: !!result?.isError,
      error: reply.error,
    };
  };
  const init = await call(anaToken, "initialize", {
    protocolVersion: "2025-06-18",
    capabilities: {},
    clientInfo: { name: "test", version: "1" },
  });
  check(
    "initialize echoes a version it supports, with instructions",
    init.result?.protocolVersion === "2025-06-18" &&
      typeof init.result?.instructions === "string",
    init,
  );
  const old = await call(anaToken, "initialize", {
    protocolVersion: "1999-01-01",
  });
  check(
    "and offers its latest for one it doesn't",
    old.result?.protocolVersion === "2025-11-25",
  );
  const notified = await rpc(anaToken, {
    jsonrpc: "2.0",
    method: "notifications/initialized",
  });
  check(
    "A notification gets 202 and no body",
    notified.status === 202 && (await notified.text()) === "",
  );
  check("ping", JSON.stringify((await call(anaToken, "ping")).result) === "{}");
  check(
    "An unknown method: -32601",
    (await call(anaToken, "nope")).error?.code === -32601,
  );
  check(
    "GET /mcp: 405",
    (
      await fetch(`${base}/mcp`, {
        headers: { authorization: `Bearer ${anaToken}` },
      })
    ).status === 405,
  );
  check(
    "An origin that isn't allowed: 403",
    (
      await rpc(
        anaToken,
        { jsonrpc: "2.0", id: 1, method: "ping" },
        { origin: "https://evil.example" },
      )
    ).status === 403,
  );
  check(
    "claude.ai's origin is allowed",
    (
      await rpc(
        anaToken,
        { jsonrpc: "2.0", id: 1, method: "ping" },
        { origin: "https://claude.ai" },
      )
    ).status === 200,
  );

  type Listed = { name: string; inputSchema: Json; annotations?: Json };
  const listed = async (token: string) =>
    ((await call(token, "tools/list")).result?.tools ?? []) as Listed[];
  const tools = await listed(anaToken);
  const names = tools.map((t) => t.name);
  check(
    "tools/list has the server's tools",
    [
      "search_notes",
      "list_notes",
      "get_note",
      "list_spaces",
      "move_note",
      "create_space",
      "set_folder_access",
      "list_macs",
    ].every((n) => names.includes(n)),
    names,
  );
  check(
    "each with a schema and annotations",
    tools.every(
      (t) =>
        t.inputSchema.type === "object" &&
        typeof t.annotations?.readOnlyHint === "boolean",
    ),
  );
  check(
    "and no Mac tools before a Mac sends some",
    !names.includes("list_speakers"),
  );
  check(
    "Nothing for managing devices or connections",
    !names.some((n) => /device|connector|revoke_mac/.test(n)),
  );

  const found = await tool(anaToken, "search_notes", { query: "quokka" });
  check(
    "Ana can't find Ben's private note",
    !found.text.includes("Quokka salary"),
    found.text,
  );
  const theirs = await tool(anaToken, "get_note", {
    note: seeded.notes["ben-private"]!,
  });
  check(
    "nor read it by ID",
    theirs.isError && !theirs.text.includes("quokka"),
    theirs.text,
  );
  const hiring = await tool(anaToken, "get_note", {
    note: seeded.notes.hiring!,
  });
  check("nor a note in a folder hidden from her", hiring.isError);
  const benFinds = await tool(await connect(ben.session), "search_notes", {
    query: "quokka",
  });
  check(
    "Ben finds his own",
    benFinds.text.includes("Quokka salary"),
    benFinds.text,
  );

  const weekly = await tool(anaToken, "get_note", {
    note: seeded.notes.weekly!,
    transcript: true,
    from_line: 2,
    to_line: 4,
  });
  check(
    "get_note reads a note in her space",
    !weekly.isError && weekly.text.includes("# Weekly sync"),
    weekly.text,
  );
  check(
    "with names for handles",
    weekly.text.includes("Ana owns the budget numbers") &&
      !weekly.text.includes("@S2 owns"),
    weekly.text,
  );
  check(
    "and the lines asked for",
    weekly.text.includes("[2] ") &&
      weekly.text.includes("[4] ") &&
      !weekly.text.includes("[5] ") &&
      !weekly.text.includes("[1] "),
  );
  const byLink = await tool(anaToken, "get_note", {
    note: `${base}/notes/${seeded.notes.weekly}`,
  });
  check(
    "A link to a note works as its ID",
    !byLink.isError && byLink.text.includes("# Weekly sync"),
  );

  const mine = await tool(anaToken, "list_notes", { scope: "mine", limit: 3 });
  check(
    "list_notes lists her own",
    mine.text.includes("Dentist and taxes") &&
      !mine.text.includes("Weekly sync"),
    mine.text,
  );
  const inSpace = await tool(anaToken, "list_notes", {
    space: "Product",
    folder: "Roadmap",
  });
  check(
    "and a folder by name",
    inSpace.text.includes("Q3 planning") &&
      !inSpace.text.includes("Weekly sync"),
    inSpace.text,
  );
  const spacesText = await tool(anaToken, "list_spaces");
  check(
    "list_spaces shows folders she can see, not hidden ones",
    spacesText.text.includes("Roadmap") &&
      spacesText.text.includes("Finance") &&
      !spacesText.text.includes("Hiring"),
    spacesText.text,
  );
  check(
    "and who sees restricted ones",
    spacesText.text.includes("only Ana Reyes, Ben Okafor can see it"),
    spacesText.text,
  );

  const moved = await tool(anaToken, "move_note", {
    note: seeded.notes["ana-private"]!,
    space: "Product",
    folder: "Product / Roadmap / Q3",
  });
  check(
    "move_note files her note in a folder",
    !moved.isError && moved.text.includes("Product / Roadmap / Q3"),
    moved.text,
  );
  check(
    "and Ben can read it there",
    (
      await query(base, ben.token, "notes.get", {
        id: seeded.notes["ana-private"],
      })
    ).status === 200,
  );
  const back = await tool(anaToken, "move_note", {
    note: seeded.notes["ana-private"]!,
    space: null,
  });
  check("and back to My notes", !back.isError);
  check(
    "where Ben can't",
    (
      await query(base, ben.token, "notes.get", {
        id: seeded.notes["ana-private"],
      })
    ).code === "NOT_FOUND",
  );
  const notHers = await tool(anaToken, "move_note", {
    note: seeded.notes.weekly!,
    space: null,
  });
  check("She can't move Ben's note", notHers.isError, notHers.text);
  const danMoves = await tool(danToken, "create_folder", {
    space: "seed-product",
    name: "Sneaky",
  });
  check(
    "Dan can't make a folder in a space he isn't in",
    danMoves.isError,
    danMoves.text,
  );

  const made = await tool(anaToken, "create_space", { name: "Agents" });
  const spaceId = /id: ([^)]+)\)/.exec(made.text)?.[1] ?? "";
  check("create_space", !made.isError && !!spaceId, made.text);
  const invited = await tool(anaToken, "invite_to_space", {
    space: "Agents",
    email: "dan@example.org",
  });
  check(
    "invite_to_space adds Dan",
    invited.text.includes("Added"),
    invited.text,
  );
  const folder = await tool(anaToken, "create_folder", {
    space: "Agents",
    name: "Private",
  });
  check("create_folder", !folder.isError, folder.text);
  const restricted = await tool(anaToken, "set_folder_access", {
    folder: "Agents / Private",
    restricted: true,
    people: [],
  });
  check(
    "set_folder_access restricts it to her",
    restricted.text.includes("Only Ana Reyes"),
    restricted.text,
  );
  const danSpaces = await tool(danToken, "list_spaces");
  check(
    "Dan sees the space but not the folder",
    danSpaces.text.includes("Agents") && !danSpaces.text.includes("Private"),
    danSpaces.text,
  );
  const role = await tool(anaToken, "set_space_role", {
    space: "Agents",
    person: "Dan",
    role: "owner",
  });
  check("set_space_role", role.text.includes("now an owner"), role.text);
  const link = await tool(anaToken, "create_share_link", {
    note: seeded.notes["ana-private"]!,
    access: "signedIn",
  });
  check("create_share_link", link.text.startsWith(`${base}/s/`), link.text);
  const revoked = await tool(anaToken, "revoke_share_link", {
    note: seeded.notes["ana-private"]!,
    link: link.text.split(" ")[0]!,
  });
  check("revoke_share_link", revoked.text.startsWith("Revoked"), revoked.text);
  const gone = await tool(anaToken, "delete_space", { space: "Agents" });
  check("delete_space", !gone.isError, gone.text);
  const invalid = await tool(anaToken, "get_note", {});
  check(
    "Missing arguments are a tool error that says which",
    invalid.isError && invalid.text.includes("note"),
    invalid.text,
  );
  const unknown = await call(anaToken, "tools/call", {
    name: "no_such_tool",
    arguments: {},
  });
  check("An unknown tool is a JSON-RPC error", unknown.error?.code === -32602);

  console.log("Relay to the Mac");
  const mac = (path: string, token: string, init: RequestInit = {}) =>
    fetch(`${base}/api/mac/agent/${path}`, {
      ...init,
      headers: {
        authorization: `Bearer ${token}`,
        "content-type": "application/json",
        ...init.headers,
      },
    });
  const catalog = {
    tools: [
      {
        name: "list_speakers",
        title: "List speakers",
        description: "The speakers on this Mac.",
        inputSchema: {
          type: "object",
          properties: { query: { type: "string" } },
        },
        annotations: { readOnlyHint: true },
      },
    ],
  };
  check(
    "A phone can't send tools",
    (
      await mac("tools", ana.phoneToken, {
        method: "PUT",
        body: JSON.stringify(catalog),
      })
    ).status === 403,
  );
  check(
    "A connector token can't either",
    (
      await mac("tools", anaToken, {
        method: "PUT",
        body: JSON.stringify(catalog),
      })
    ).status === 401,
  );
  const put = await mac("tools", ana.token, {
    method: "PUT",
    body: JSON.stringify(catalog),
  });
  check(
    "Ana's Mac sends its tools",
    put.status === 200 && ((await put.json()) as Json).ok === true,
  );
  const withMac = await listed(anaToken);
  const speakers = withMac.find((t) => t.name === "list_speakers");
  check(
    "tools/list now has the Mac's tool, with a mac argument",
    !!speakers &&
      !!(speakers.inputSchema.properties as Json).mac &&
      !!(speakers.inputSchema.properties as Json).query,
    speakers,
  );
  check(
    "Dan's list has no Mac tools",
    !(await listed(danToken)).some((t) => t.name === "list_speakers"),
  );
  const offline = await tool(anaToken, "list_speakers");
  check(
    "With the Mac not polling: it isn't connected",
    offline.isError &&
      offline.text.startsWith("Your Mac isn't connected right now"),
    offline.text,
  );
  const macs = await tool(anaToken, "list_macs");
  check(
    "list_macs shows it offline",
    /Ana's Mac · ID \S+ · offline/.test(macs.text),
    macs.text,
  );

  const poll = () => mac("next", ana.token);
  const polling = poll();
  await new Promise((r) => setTimeout(r, 500));
  const macsOnline = await tool(anaToken, "list_macs");
  check(
    "While it polls it's online",
    macsOnline.text.includes("online now") &&
      macsOnline.text.includes("Mac tools go here"),
    macsOnline.text,
  );
  const pending = tool(anaToken, "list_speakers", {
    query: "Ana",
    mac: "Ana's Mac",
  });
  const delivered = await polling;
  const request = (await delivered.json()) as {
    id: string;
    tool: string;
    arguments: Json;
    app: string;
  };
  check(
    "The poll gets the call, without the mac argument",
    delivered.status === 200 &&
      request.tool === "list_speakers" &&
      JSON.stringify(request.arguments) === '{"query":"Ana"}' &&
      request.app === "Claude",
    request,
  );
  check(
    "Ben's Mac can't answer it",
    (
      await mac(`results/${request.id}`, ben.token, {
        method: "POST",
        body: JSON.stringify({ text: "x", isError: false }),
      })
    ).status === 404,
  );
  const answered = await mac(`results/${request.id}`, ana.token, {
    method: "POST",
    body: JSON.stringify({ text: "S1 Ana (you)\nS2 Ben", isError: false }),
  });
  check("Ana's Mac posts the result", answered.status === 200);
  const relayed = await pending;
  check(
    "and the MCP call returns it",
    !relayed.isError && relayed.text === "S1 Ana (you)\nS2 Ben",
    relayed,
  );
  check(
    "A result for no call: 404",
    (
      await mac("results/nope", ana.token, {
        method: "POST",
        body: JSON.stringify({ text: "x", isError: false }),
      })
    ).status === 404,
  );

  // A poll dropped mid-wait doesn't swallow the next call.
  const dropped = new AbortController();
  const droppedPoll = mac("next", ana.token, { signal: dropped.signal }).catch(
    () => null,
  );
  await new Promise((r) => setTimeout(r, 500));
  dropped.abort();
  await droppedPoll;
  await new Promise((r) => setTimeout(r, 300));
  const second2 = tool(anaToken, "list_speakers", {});
  await new Promise((r) => setTimeout(r, 300));
  const again = await poll();
  const retried =
    again.status === 200 ? ((await again.json()) as { id: string }) : null;
  check(
    "After a dropped poll, the next poll gets the call",
    !!retried?.id,
    again.status,
  );
  if (retried) {
    await mac(`results/${retried.id}`, ana.token, {
      method: "POST",
      body: JSON.stringify({ text: "No speakers", isError: true }),
    });
  }
  const errorResult = await second2;
  check(
    "and an error result comes back as one",
    errorResult.isError && errorResult.text === "No speakers",
    errorResult,
  );

  const idle = await mac("next", ben.token);
  check("A poll with nothing for it ends with 204", idle.status === 204);
  check(
    "A phone can't poll",
    (await mac("next", ana.phoneToken)).status === 403,
  );

  // Two Macs with the same name: the name alone mustn't pick one.
  const firstId = /Ana's Mac · ID (\S+)/.exec(
    (await tool(anaToken, "list_macs")).text,
  )?.[1];
  await database.execute({
    sql: "INSERT INTO hobola_device (id, userId, name, kind, tokenHash, createdAt) VALUES ('second-mac', ?, ?, 'mac', 'second-mac-hash', ?)",
    args: [ana.id, "Ana's Mac", Math.floor(Date.now() / 1000)],
  });
  const ambiguous = await tool(anaToken, "list_speakers", {
    mac: "Ana's Mac",
  });
  check(
    "A name two Macs share asks for the ID",
    ambiguous.isError &&
      ambiguous.text.includes("could be") &&
      ambiguous.text.includes("second-mac") &&
      !!firstId &&
      ambiguous.text.includes(firstId),
    ambiguous.text,
  );
  const byId = await tool(anaToken, "list_speakers", { mac: "second-mac" });
  check(
    "An ID picks that Mac",
    byId.isError && byId.text.includes("doesn't have list_speakers"),
    byId.text,
  );
  await database.execute("DELETE FROM hobola_device WHERE id = 'second-mac'");

  console.log("Connected apps on the website");
  const apps = await query<{ id: string; name: string }[]>(
    base,
    ana.token,
    "connectors.list",
  );
  check(
    "Ana's connected apps list Claude",
    apps.data?.length === 1 && apps.data[0]!.name === "Claude",
    apps.data,
  );
  check(
    "Ben can't disconnect hers",
    (
      await mutate(base, ben.token, "connectors.revoke", {
        id: apps.data![0]!.id,
      })
    ).status === 200 &&
      (await rpc(anaToken, { jsonrpc: "2.0", id: 1, method: "ping" }))
        .status === 200,
  );
  await database.execute(
    "UPDATE hobola_user SET email = 'ana@outside.example' WHERE id = 'seed-ana'",
  );
  check(
    "A connector loses access when its owner is no longer allowed",
    (await rpc(anaToken, { jsonrpc: "2.0", id: 1, method: "ping" })).status ===
      401,
  );
  await database.execute(
    "UPDATE hobola_user SET email = 'ana@example.org' WHERE id = 'seed-ana'",
  );
  await mutate(base, ana.token, "connectors.revoke", { id: apps.data![0]!.id });
  check(
    "Disconnecting it stops its token",
    (await rpc(anaToken, { jsonrpc: "2.0", id: 1, method: "ping" })).status ===
      401,
  );
});
finish();
