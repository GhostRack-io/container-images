// Disposable TLS core for both final Amp images. All credentials and jobs
// are fixtures and the containers share only a disconnected loopback.
import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:https";
import { setTimeout as delay } from "node:timers/promises";

const directory = "/tmp/amp-smoke";
const bearer = "fixture-instance-bearer";
const first = "00000000-0000-4000-8000-000000000017";
const second = "00000000-0000-4000-8000-000000000018";
const assignment = (account_id, assignment_epoch) => ({ account_id, assignment_epoch });
const old = assignment(first, 101);
const replacement = assignment(first, 102);
const stable = assignment(second, 201);
const unseen = assignment(second, 17);
const connection = (assigned, amp_token, amp_url = null) => ({ ...assigned, amp_token, amp_url });
const kept = connection(stable, "fixture-other-provider");
const before = {
    version: "before", state: "active", releases: [],
    connections: [connection(old, "fixture-moving-provider", "https://old.ampcode.com"), kept],
};
const after = {
    version: "after", state: "active", releases: [old, unseen],
    connections: [connection(replacement, "fixture-moving-provider", "https://new.ampcode.com"), kept],
};
const observations = new Set();
const submissions = new Map();
let phase = "initial";
let sawBatch = false;

const server = createServer({
    key: readFileSync(`${directory}/site.key`),
    cert: readFileSync(`${directory}/site.crt`),
}, async (request, response) => {
    const chunks = [];
    for await (const data of request) chunks.push(data);
    const body = Buffer.concat(chunks).toString();
    const url = new URL(request.url, "https://localhost");
    const json = (value, status = 200) => {
        response.writeHead(status, { "Content-Type": "application/json" });
        response.end(JSON.stringify(value));
    };
    assert.equal(request.method, "POST");
    if (url.pathname === "/v1/instance-identity/token") {
        assert.deepEqual(JSON.parse(body), { app: "amp_orbs", secret: "0".repeat(64) });
        assert.equal(request.headers.authorization, undefined);
        return json({ token: bearer });
    }
    assert.equal(request.headers.authorization, `Bearer ${bearer}`);
    switch (url.pathname) {
        case "/api/mut/v1/apps/amp_orbs/guest/orb/bootstrap":
            if (url.searchParams.get("after") === "0") {
                return json({ generation: 1, orb_token: "fixture-orb-secret", amp_url: null });
            }
            await delay(250);
            response.writeHead(204).end();
            return;
        case "/api/mut/v1/apps/amp_orbs/guest/coordinator/connections":
            if (phase === "initial"
                && observations.has("101:running")
                && observations.has("201:running")
                && existsSync(`${directory}/provider/isolation-ok`)) {
                assert(sawBatch);
                assert.equal(submissions.size, 2);
                phase = "outage";
                response.writeHead(503).end();
                writeFileSync(`${directory}/poll-failed`, "ok\n");
                return;
            }
            if (phase === "outage"
                && existsSync(`${directory}/provider/transient-ok`)) {
                assert.equal(url.searchParams.get("version"), "before");
                phase = "replaced";
            }
            await delay(250);
            if (phase === "outage") {
                response.writeHead(503).end();
                return;
            }
            return json(phase === "replaced" ? after : before);
        case "/api/mut/v1/apps/amp_orbs/guest/coordinator/reports": {
            const reports = JSON.parse(body);
            for (const report of reports) {
                const { account_id, assignment_epoch, provider_state } = report;
                const expected = [old, stable, replacement, unseen]
                    .find((entry) => entry.assignment_epoch === assignment_epoch);
                assert.equal(account_id, expected?.account_id);
                observations.add(`${assignment_epoch}:${provider_state}`);
            }
            if (["101:stopped", "17:stopped", "102:running"]
                .every((report) => observations.has(report))) {
                assert.equal(phase, "replaced");
                writeFileSync(`${directory}/reports-ok`, "ok\n");
            }
            return json({ accepted: reports.length, ignored: 0 });
        }
        case "/api/mut/v1/apps/amp_orbs/guest/coordinator/jobs": {
            const job = JSON.parse(body);
            const { request_id, account_id, assignment_epoch, orb_id, operation, orb_token, snapshot_id } = job;
            assert.equal(account_id, first);
            assert.equal(assignment_epoch, 101);
            assert(!("key" in job));
            if (orb_id === "fixture-one") {
                assert.equal(operation, "spawn");
                assert.equal(orb_token, "fixture-job-token");
                assert.equal(snapshot_id, undefined);
            } else {
                assert.equal(orb_id, "fixture-two");
                assert.equal(operation, "pause");
                assert.equal(orb_token, undefined);
                assert.equal(snapshot_id, "fixture-snapshot");
            }
            assert(!submissions.has(request_id));
            submissions.set(request_id, orb_id);
            return json({ job_id: request_id }, 202);
        }
        case "/api/mut/v1/apps/amp_orbs/guest/coordinator/jobs/wait": {
            const waited = JSON.parse(body);
            sawBatch ||= waited.length === 2;
            await delay(350);
            const jobs = waited.map(({ job_id, after: cursor }) => {
                assert(submissions.has(job_id));
                assert(cursor === 0 || cursor === 1);
                return {
                    job_id, state: cursor === 0 ? "running" : "done", next: cursor + 1,
                    lines: [{ line: cursor === 0 ? "fixture first line" : "fixture second line" }],
                };
            });
            return json({ jobs, unknown: [] });
        }
        default:
            throw new Error("unexpected guest route");
    }
});
server.listen(8443, "127.0.0.1", () => writeFileSync(`${directory}/listening`, "ok\n"));
