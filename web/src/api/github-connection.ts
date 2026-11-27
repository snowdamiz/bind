import * as v from "valibot";
import { ApiFailure, readBody, readError, send, unexpectedStatus, type ApiPath } from "./client.ts";
import { decimal, I64_MAX } from "./wire.ts";

const GitHubId = v.pipe(decimal(I64_MAX, "a GitHub ID"), v.notValue("0"));
const InstallationId = v.pipe(GitHubId, v.brand("GitHubInstallationId"));
const RepoId = v.pipe(GitHubId, v.brand("GitHubRepositoryId"));

export type GitHubInstallationId = v.InferOutput<typeof InstallationId>;
export type GitHubRepoId = v.InferOutput<typeof RepoId>;

type Callback =
  | { kind: "start" }
  | { kind: "invalid" }
  | { kind: "picker"; installationId: GitHubInstallationId };

export function parseGitHubCallback(search: string): Callback {
  const ids = new URLSearchParams(search).getAll("installation_id");
  if (ids.length === 0) return { kind: "start" };
  const result = v.safeParse(InstallationId, ids[0]);
  return ids.length === 1 && result.success
    ? { kind: "picker", installationId: result.output }
    : { kind: "invalid" };
}

const Started = v.object({
  url: v.pipe(
    v.string(),
    v.regex(/^https:\/\/github\.com\/apps\/[a-z0-9]+(?:-+[a-z0-9]+)*\/installations\/new\?state=[0-9a-fA-F]{64}$/,
      "expected a GitHub App installation URL with a 64-digit hexadecimal state"),
  ),
});

const Repository = v.object({
  repo_id: RepoId,
  full_name: v.nullable(v.string()),
  default_ref: v.string(),
  private: v.nullable(v.boolean()),
  linked: v.boolean(),
});

const Repositories = v.object({
  installation_id: InstallationId,
  repositories: v.pipe(v.array(Repository),
    v.check((repos) => new Set(repos.map((repo) => repo.repo_id)).size === repos.length, "duplicate repository IDs")),
});

const Linked = v.object({
  linked_repo_ids: v.pipe(v.array(RepoId), v.check((ids) => new Set(ids).size === ids.length, "duplicate linked IDs")),
});

export type GitHubRepository = v.InferOutput<typeof Repository>;

type ProjectRequest = { projectId: string; signal: AbortSignal };
type InstallationRequest = ProjectRequest & { installationId: GitHubInstallationId };

function githubPath(projectId: string, action: "connect" | "repositories"): ApiPath {
  return `/v1/projects/${encodeURIComponent(projectId)}/github/${action}`;
}

export async function startGitHubConnection({ projectId, csrfToken, signal }: ProjectRequest & { csrfToken: string }) {
  const path = githubPath(projectId, "connect");
  const response = await send(path, { method: "POST", json: {}, csrfToken, signal });
  if (response.status !== 201) throw unexpectedStatus(path, response, await readError(response));
  return (await readBody(path, response, Started)).url;
}

export async function fetchGitHubRepositories({ projectId, installationId, signal }: InstallationRequest) {
  const path: ApiPath = `${githubPath(projectId, "repositories")}?installation_id=${encodeURIComponent(installationId)}`;
  const response = await send(path, { method: "GET", signal });
  if (response.status !== 200) throw unexpectedStatus(path, response, await readError(response));
  const { installation_id, repositories } = await readBody(path, response, Repositories);
  if (installation_id !== installationId) {
    throw new ApiFailure(path, { kind: "contract", detail: "installation ID mismatch" }, "GitHub installation ID mismatch.");
  }
  return repositories;
}

export async function linkGitHubRepositories({ projectId, installationId, repoIds, csrfToken, signal }:
  InstallationRequest & { repoIds: readonly GitHubRepoId[]; csrfToken: string }) {
  const path = githubPath(projectId, "repositories");
  const response = await send(path, { method: "POST", json: { installation_id: installationId, repo_ids: repoIds }, csrfToken, signal });
  if (response.status !== 200) throw unexpectedStatus(path, response, await readError(response));
  const { linked_repo_ids } = await readBody(path, response, Linked);
  const requested = new Set(repoIds);
  if (linked_repo_ids.some((id) => !requested.has(id))) {
    throw new ApiFailure(path, { kind: "contract", detail: "unexpected linked ID" }, "GitHub linked a repository outside this selection.");
  }
  return linked_repo_ids;
}
