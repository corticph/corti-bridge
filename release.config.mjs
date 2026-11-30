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

export default {
    branches: ["main"],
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
    ],
};
