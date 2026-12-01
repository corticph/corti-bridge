import { readFileSync } from "node:fs";

const REPO = "https://github.com/corticph/corti-bridge";
// package.json owns the name; resolved from this file so the config loads from any cwd
const { name: PACKAGE } = JSON.parse(readFileSync(new URL("./package.json", import.meta.url), "utf8"));

// Shared by both plugins: the notes generator's default pattern has no `!`, so a breaking
// `feat!:` commit would bump the major version yet be missing from its own release notes.
const PARSER_OPTS = {
    headerPattern: /^(\w*)(?:\((.*)\))?(!)?: (.*)$/,
    headerCorrespondence: ["type", "scope", "breaking", "subject"],
    breakingHeaderPattern: /^(\w*)(?:\((.*)\))?!: (.*)$/,
};

const CONVENTIONAL = /^(\w+)(\([^)]*\))?(!)?:\s*(.+)$/;
const PR_SUFFIX = /\s*\(#(\d+)\)\s*$/;
const LISTED_KINDS = ["feat", "fix", "revert"];
const MAX_LINES = 8;
const MAX_SUBJECT = 160;

const escapeSlack = (text) => text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
// Cuts escaped text so entities count toward the cap; a trailing & here is always a split entity
const cut = (text) => (text.length > MAX_SUBJECT ? `${text.slice(0, MAX_SUBJECT - 1).replace(/&[a-z]*$/, "")}…` : text);

/**
 * Change lines for the Slack notice: breaking first, then feat, fix and revert,
 * each linked to its PR and capped so the section stays inside Slack's limits.
 *
 * Releases are squash-merged, so a commit subject here IS the PR title.
 */
export function releaseLines(commits) {
    const groups = { breaking: [], feat: [], fix: [], revert: [] };
    for (const commit of commits ?? []) {
        const match = CONVENTIONAL.exec((commit.subject ?? "").trim());
        if (!match) continue;
        const [, kind, scope, bang, rest] = match;
        const breaking = Boolean(bang) || /BREAKING[ -]CHANGE/.test(commit.body ?? "");
        if (!breaking && !LISTED_KINDS.includes(kind)) continue;
        const text = rest.replace(PR_SUFFIX, "").trim();
        if (!text) continue;
        const pr = PR_SUFFIX.exec(rest)?.[1];
        const conventional = `${kind}${scope ?? ""}`;
        const label = breaking ? `breaking · ${conventional} — ${text}` : `${conventional}: ${text}`;
        const link = pr ? ` (<${REPO}/pull/${pr}|#${pr}>)` : "";
        groups[breaking ? "breaking" : kind].push(`• ${cut(escapeSlack(label))}${link}`);
    }
    const lines = [...new Set(Object.values(groups).flat())];
    if (lines.length <= MAX_LINES) return lines;
    return [...lines.slice(0, MAX_LINES), `…and ${lines.length - MAX_LINES} more in the changelog`];
}

export function slackSuccessMessage(_pluginConfig, context) {
    const { nextRelease, commits } = context;
    const version = nextRelease.version;
    const lines = releaseLines(commits);
    const headline = `Released <${REPO}/releases/tag/v${version}|*v${version}*> of \`${PACKAGE}\``;
    return {
        text: `Released ${version} of ${PACKAGE}`,
        blocks: [
            {
                type: "section",
                text: {
                    type: "mrkdwn",
                    text: lines.length > 0 ? `${headline}\n${lines.join("\n")}` : headline,
                },
            },
            {
                type: "context",
                elements: [
                    {
                        type: "mrkdwn",
                        text: `<${REPO}/releases/tag/v${version}|Full changelog>`,
                    },
                ],
            },
        ],
    };
}

// The plugin fails a release that has no webhook, so it joins only once the secret exists.
const slack = process.env.SLACK_WEBHOOK
    ? [
          [
              "semantic-release-slack-bot",
              {
                  notifyOnSuccess: true,
                  notifyOnFail: false,
                  markdownReleaseNotes: false,
                  packageName: PACKAGE,
                  onSuccessFunction: slackSuccessMessage,
                  slackWebhookEnVar: "SLACK_WEBHOOK",
                  // Only stable releases are announced.
                  branchesConfig: [{ pattern: "alpha", notifyOnSuccess: false }],
              },
          ],
      ]
    : [];

export default {
    // A push to alpha publishes 1.x.y-alpha.N under the alpha dist-tag.
    branches: ["main", { name: "alpha", prerelease: true }],
    plugins: [
        ["@semantic-release/commit-analyzer", { parserOpts: PARSER_OPTS }],
        ["@semantic-release/release-notes-generator", { parserOpts: PARSER_OPTS }],
        "@semantic-release/npm",
        [
            "@semantic-release/github",
            {
                successComment: `Released in [v\${nextRelease.version}](${REPO}/releases/tag/v\${nextRelease.version}).\n\nChangelog and contributors are on the [release page](${REPO}/releases/tag/v\${nextRelease.version}). Also published to [npm](https://www.npmjs.com/package/${PACKAGE}/v/\${nextRelease.version}).`,
            },
        ],
        ...slack,
    ],
};
