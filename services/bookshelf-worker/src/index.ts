import {
  handleAdminGcR2,
  handleAdminIngest,
  handleDeleteItem,
  handleGetContent,
  handleGetManifest,
  handleListCatalog,
  handlePutItem,
  handlePutProgress,
} from "./bookshelf";
import { errorResponse, jsonResponse } from "./crypto";
import {
  handleActivateGet,
  handleActivatePost,
  handleBackchannelLogout,
  handleDeviceApprove,
  handleDeviceRevoke,
  handleDeviceStart,
  handleDeviceToken,
  handleOidcCallback,
  handleOidcLogin,
  handleOwnerLogin,
} from "./mikaki_auth";

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const start = Date.now();
    const url = new URL(request.url);
    const path = url.pathname;
    const method = request.method.toUpperCase();
    let response: Response;

    try {
      if (method === "GET" && path === "/healthz") {
        response = jsonResponse({ ok: true, service: "nihos-bookshelf-preview" });
      } else if (method === "GET" && path === "/v1/auth/oidc/login") {
        response = await handleOidcLogin(request, env);
      } else if (method === "GET" && path === "/oidc/callback") {
        response = await handleOidcCallback(request, env);
      } else if (method === "POST" && path === "/backchannel") {
        response = await handleBackchannelLogout(request, env);
      } else if (method === "GET" && path === "/activate") {
        response = await handleActivateGet(request, env);
      } else if (method === "POST" && path === "/activate") {
        response = await handleActivatePost(request, env);
      } else if (method === "POST" && path === "/v1/auth/owner/login") {
        response = await handleOwnerLogin(request, env);
      } else if (method === "POST" && path === "/v1/auth/device/start") {
        response = await handleDeviceStart(request, env);
      } else if (method === "POST" && path === "/v1/auth/device/approve") {
        response = await handleDeviceApprove(request, env);
      } else if (method === "POST" && path === "/v1/auth/device/token") {
        response = await handleDeviceToken(request, env);
      } else if (method === "GET" && path === "/v1/catalog") {
        response = await handleListCatalog(env);
      } else if (method === "GET" && path === "/v1/bookshelf/manifest") {
        response = await handleGetManifest(request, env);
      } else if (method === "POST" && path === "/v1/admin/ingest") {
        response = await handleAdminIngest(request, env);
      } else if (method === "POST" && path === "/v1/admin/gc-r2") {
        response = await handleAdminGcR2(request, env);
      } else {
        const revokeMatch = /^\/v1\/devices\/([^/]+)\/revoke$/.exec(path);
        const contentMatch = /^\/v1\/bookshelf\/items\/([^/]+)\/content$/.exec(path);
        const progressMatch = /^\/v1\/bookshelf\/items\/([^/]+)\/progress$/.exec(path);
        const itemMatch = /^\/v1\/bookshelf\/items\/([^/]+)$/.exec(path);

        if (method === "POST" && revokeMatch) {
          response = await handleDeviceRevoke(request, env, decodeURIComponent(revokeMatch[1]));
        } else if (method === "GET" && contentMatch) {
          response = await handleGetContent(request, env, decodeURIComponent(contentMatch[1]));
        } else if (method === "PUT" && progressMatch) {
          response = await handlePutProgress(request, env, decodeURIComponent(progressMatch[1]));
        } else if (method === "PUT" && itemMatch) {
          response = await handlePutItem(request, env, decodeURIComponent(itemMatch[1]));
        } else if (method === "DELETE" && itemMatch) {
          response = await handleDeleteItem(request, env, decodeURIComponent(itemMatch[1]));
        } else {
          response = errorResponse("not_found", 404);
        }
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : "unexpected_error";
      console.error(JSON.stringify({ event: "worker_error", method, path, error: msg }));
      response = errorResponse("server_error", 500);
    }

    console.log(
      JSON.stringify({
        event: "http_request",
        method,
        path,
        status: response.status,
        ms: Date.now() - start,
      }),
    );
    return response;
  },
} satisfies ExportedHandler<Env>;
