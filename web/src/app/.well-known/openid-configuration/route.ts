import { preflight } from "~/server/oauth";
import { authorizationServerMetadata } from "~/server/oauth-metadata";

export const dynamic = "force-dynamic";

export const GET = (request: Request) => authorizationServerMetadata(request);
export const OPTIONS = preflight;
