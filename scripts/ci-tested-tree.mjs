#!/usr/bin/env node

// Lets a push to main skip checks that a pull request already passed on exactly
// the same files. `name` prints the marker a passing pull-request run uploads;
// `check` looks for that marker. Every doubt, including any error, runs the checks.

import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

// GitHub restores a pull request's caches only from its own branch or main, so a
// push that changes a cache key must still run to save the new cache on main.
const cacheKeyFiles = /(?:\.gradle(?:\.kts)?|gradle-wrapper\.properties|libs\.versions\.toml|package-lock\.json|yarn\.lock)$/;

export function markerName(workflow, tree) {
  return `tested-tree-${workflow}-${tree}`;
}

export function changesCacheKey(files) {
  return files.some((file) => cacheKeyFiles.test(file));
}

// A fork can upload an artifact with any name, so the marker counts only when a
// successful pull-request run of this workflow, from this repository, made it.
export function isTrustedMarker(artifact, run, workflow) {
  return artifact.expired === false
    && artifact.workflow_run.head_repository_id === artifact.workflow_run.repository_id
    && run.event === "pull_request"
    && run.conclusion === "success"
    && run.path.split("@")[0] === `.github/workflows/${workflow}.yml`;
}

function git(...args) {
  return execFileSync("git", args, { encoding: "utf8" }).trim();
}

async function api(path) {
  const response = await fetch(`${process.env.GITHUB_API_URL}/repos/${process.env.GITHUB_REPOSITORY}/${path}`, {
    headers: { Accept: "application/vnd.github+json", Authorization: `Bearer ${process.env.GH_TOKEN}` },
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error(`GitHub API ${path}: HTTP ${response.status}`);
  return response.json();
}

async function findTestedRun(workflow, before) {
  if (changesCacheKey(git("diff", "--name-only", "--no-renames", before, "HEAD").split("\n"))) {
    console.log("This push changes a cache key, so it runs to refresh the caches on main.");
    return null;
  }
  const name = markerName(workflow, git("rev-parse", "HEAD^{tree}"));
  const { artifacts } = await api(`actions/artifacts?name=${name}`);
  for (const artifact of artifacts) {
    const run = await api(`actions/runs/${artifact.workflow_run.id}`);
    if (isTrustedMarker(artifact, run, workflow)) return run.html_url;
  }
  return null;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [command, workflow, before] = process.argv.slice(2);
  if (command === "name") {
    console.log(markerName(workflow, git("rev-parse", "HEAD^{tree}")));
  } else if (command === "check") {
    let testedRun = null;
    try {
      testedRun = await findTestedRun(workflow, before);
    } catch (error) {
      console.log(`Could not look up earlier results: ${error.message}`);
    }
    console.log(testedRun ? `Skipping: ${testedRun} passed on these exact files.` : "Running the checks.");
    appendFileSync(process.env.GITHUB_OUTPUT, `tested=${testedRun !== null}\n`);
  } else {
    throw new Error("Usage: ci-tested-tree.mjs name <workflow> | check <workflow> <before-sha>");
  }
}
