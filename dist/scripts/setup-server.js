#!/usr/bin/env node
/**
 * BDP Server Setup Script
 *
 * Run on the server: node setup-server.js
 *
 * Sets up:
 *   1. PostgreSQL databases (all 19 BDP service databases)
 *   2. Keycloak realm, client, roles, and test user
 */

const { execSync } = require("child_process");
const http = require("http");
const https = require("https");
const crypto = require("crypto");

// ── Config ──────────────────────────────────────────────────────────────
const PG_HOST = process.env.POSTGRES_HOST || "localhost";
const PG_PORT = process.env.POSTGRES_PORT || "5432";
const PG_USER = process.env.POSTGRES_USER || "postgres";
const PG_PASS = process.env.POSTGRES_PASSWORD || "postgres";

const KC_BASE = process.env.KEYCLOAK_URL || "http://localhost:8080";
const KC_ADMIN = process.env.KEYCLOAK_ADMIN || "admin";
const KC_PASS = process.env.KEYCLOAK_ADMIN_PASSWORD || "admin";
const KC_REALM = "bdp";
const KC_CLIENT_ID = "bdp-ui";
// SERVER_IP is the BROWSER-FACING IP/host of this server. It is NOT derivable
// on the host (the private NIC address differs from the public IP the browser
// uses), so it must be supplied explicitly. A wrong/guessed value would rewrite
// every Keycloak redirect URI and break all logins — so refuse to continue
// rather than fall back to a stale hardcoded IP.
const SERVER_IP = process.env.SERVER_IP;
// Browser-facing origin of the BDP UI, used for the bdp-ui client's redirect
// URIs and web origins. Defaults to http://<SERVER_IP>:3000 (plain-HTTP/IP
// deploy); first-boot passes an https://<domain> origin when TLS is enabled.
const UI_ORIGIN = process.env.UI_ORIGIN || (SERVER_IP ? `http://${SERVER_IP}:3000` : "");

const DATABASES = [
  "bdp_auth", "bdp_catalog", "bdp_security", "bdp_sql", "bdp_domain",
  "bdp_backup", "bdp_config", "bdp_metering", "bdp_license", "bdp_update",
  "bdp_keymanager", "bdp_notification", "bdp_pipeline", "bdp_storage",
  "bdp_cloud", "bdp_cluster_registry", "bdp_registry", "bdp_service",
  "bdp_oracle_migration",
];

const BDP_ROLES = [
  "admin",
  "operator",
  "data-engineer",
  "data-steward",
  "pipeline-dev",
  "data-analyst",
  "viewer",
];

// Seeded Keycloak persona accounts and their exact BDP realm roles.
// Non-admin personas NEVER receive the 'admin' role, so multi-persona RBAC and
// handoff flows (QA T003/T004/T007) can be verified end-to-end with distinct
// scoped permissions.
//
// Only admin and engineer carry a known default password: the k8s seed job and
// the VM first boot replace those two straight after this script runs. Nothing
// replaces the others, so they must never get a guessable one (see
// seedPassword) -- installs can be reachable from the public internet.
const SEED_USERS = [
  {
    username: "admin",
    password: "admin",
    email: "admin@bdp.local",
    firstName: "BDP",
    lastName: "Admin",
    roles: BDP_ROLES,
  },
  {
    username: "engineer",
    password: "engineer",
    email: "engineer@bdp.local",
    firstName: "BDP",
    lastName: "Engineer",
    roles: ["data-engineer"],
  },
  {
    username: "analyst",
    email: "analyst@bdp.local",
    firstName: "BDP",
    lastName: "Analyst",
    roles: ["data-analyst"],
  },
  {
    username: "scientist",
    email: "scientist@bdp.local",
    firstName: "BDP",
    lastName: "Scientist",
    roles: ["pipeline-dev", "data-analyst"],
  },
  {
    username: "steward",
    email: "steward@bdp.local",
    firstName: "BDP",
    lastName: "Steward",
    roles: ["data-steward"],
  },
  {
    username: "operator",
    email: "operator@bdp.local",
    firstName: "BDP",
    lastName: "Operator",
    roles: ["operator"],
  },
  {
    username: "viewer",
    email: "viewer@bdp.local",
    firstName: "BDP",
    lastName: "Viewer",
    roles: ["viewer"],
  },
];

const SEED_USER_ROLES = Object.fromEntries(
  SEED_USERS.map((u) => [u.username, u.roles])
);

// Maps BDP realm roles to MinIO IAM policy names (provisioned as client roles
// on `bdp-minio` and attached as composites to the corresponding realm roles).
// Roles omitted here (e.g. `viewer`, `data-steward`, `pipeline-dev`) receive no
// `policy` claim and are denied at the MinIO Console.
const MINIO_ROLE_POLICY_MAP = {
  admin: "consoleAdmin",
  operator: "bdp-minio-operator",
  "data-engineer": "bdp-minio-engineer",
  "data-analyst": "bdp-minio-analyst",
};

const MINIO_POLICY_MAPPER = {
  name: "minio-policy",
  protocol: "openid-connect",
  protocolMapper: "oidc-usermodel-client-role-mapper",
  config: {
    "usermodel.clientRoleMapping.clientId": "bdp-minio",
    "claim.name": "policy",
    "jsonType.label": "String",
    "multivalued": "true",
    "id.token.claim": "true",
    "access.token.claim": "true",
    "userinfo.token.claim": "true",
  },
};

// Configure role-driven MinIO OIDC policy mapping on `bdp-minio`:
// 1. Replaces any legacy `oidc-hardcoded-claim-mapper` (which granted
//    `consoleAdmin` to every user) with `oidc-usermodel-client-role-mapper`.
// 2. Creates client roles on `bdp-minio` matching MinIO IAM policy names.
// 3. Attaches each client role as a composite of its BDP realm role.
async function configureMinioPolicyMapper(token, api = { kcGet, kcPost, kcDelete }) {
  const minioListRes = await api.kcGet(
    `/admin/realms/${KC_REALM}/clients?clientId=bdp-minio`,
    token
  );
  if (minioListRes.status !== 200) return false;
  const minioClients = JSON.parse(minioListRes.body);
  if (minioClients.length === 0) return false;
  const clientUuid = minioClients[0].id;
  const mappersPath = `/admin/realms/${KC_REALM}/clients/${clientUuid}/protocol-mappers/models`;

  const existingRes = await api.kcGet(mappersPath, token);
  let needCreate = true;
  if (existingRes.status === 200) {
    const existingMappers = JSON.parse(existingRes.body);
    const existing = existingMappers.find((m) => m.name === MINIO_POLICY_MAPPER.name);
    if (existing) {
      const sameType = existing.protocolMapper === MINIO_POLICY_MAPPER.protocolMapper;
      const sameClaim = existing.config && existing.config["claim.name"] === "policy";
      const sameClient = existing.config
        && existing.config["usermodel.clientRoleMapping.clientId"] === "bdp-minio";
      if (sameType && sameClaim && sameClient) {
        needCreate = false;
        ok("MinIO role-driven policy mapper exists");
      } else {
        const delRes = await api.kcDelete(`${mappersPath}/${existing.id}`, token);
        if (delRes.status === 204 || delRes.status === 200) {
          ok(`Replaced legacy MinIO policy mapper (${existing.protocolMapper})`);
        } else {
          warn(`Could not delete legacy MinIO policy mapper: ${delRes.status}`);
        }
      }
    }
  }

  if (needCreate) {
    const mapperRes = await api.kcPost(mappersPath, token, MINIO_POLICY_MAPPER);
    if (mapperRes.status === 201) ok("MinIO role-driven policy mapper added");
    else if (mapperRes.status === 409) ok("MinIO role-driven policy mapper exists");
    else warn(`MinIO policy mapper: ${mapperRes.status} ${mapperRes.body}`);
  }

  // Ensure MinIO policy client roles exist and bind them as composites to BDP realm roles.
  const clientRolesPath = `/admin/realms/${KC_REALM}/clients/${clientUuid}/roles`;
  for (const [realmRole, policyName] of Object.entries(MINIO_ROLE_POLICY_MAP)) {
    const createRoleRes = await api.kcPost(clientRolesPath, token, {
      name: policyName,
      description: `MinIO IAM policy '${policyName}'`,
    });
    if (createRoleRes.status !== 201 && createRoleRes.status !== 409) {
      warn(`MinIO client role '${policyName}': ${createRoleRes.status}`);
    }

    const roleGetRes = await api.kcGet(
      `${clientRolesPath}/${encodeURIComponent(policyName)}`,
      token
    );
    if (roleGetRes.status !== 200) {
      warn(`Could not fetch MinIO client role '${policyName}': ${roleGetRes.status}`);
      continue;
    }
    const clientRole = JSON.parse(roleGetRes.body);
    const compRes = await api.kcPost(
      `/admin/realms/${KC_REALM}/roles/${encodeURIComponent(realmRole)}/composites`,
      token,
      [{ id: clientRole.id, name: clientRole.name, clientRole: true, containerId: clientUuid }]
    );
    if (compRes.status === 204) {
      ok(`Bound realm role '${realmRole}' -> MinIO policy '${policyName}'`);
    } else {
      warn(`Composite '${realmRole}' -> '${policyName}': ${compRes.status}`);
    }
  }
  return true;
}

const TOOL_CLIENTS = [
  { clientId: "bdp-nifi",                  key: "nifi",                  secret: "bdp-nifi-secret",                  name: "NiFi" },
  { clientId: "bdp-airflow",               key: "airflow",               secret: "bdp-airflow-secret",               name: "Airflow" },
  { clientId: "bdp-superset",              key: "superset",              secret: "bdp-superset-secret",              name: "Superset" },
  { clientId: "bdp-minio",                 key: "minio",                 secret: "bdp-minio-secret",                 name: "MinIO" },
  { clientId: "bdp-kafka-ui",              key: "kafka-ui",              secret: "bdp-kafka-ui-secret",              name: "Kafka UI" },
  { clientId: "bdp-jupyterhub",            key: "jupyterhub",            secret: "bdp-jupyterhub-secret",            name: "JupyterHub" },
  { clientId: "bdp-mlflow",                key: "mlflow",                secret: "bdp-mlflow-secret",                name: "MLflow" },
  { clientId: "bdp-trino",                 key: "trino",                 secret: "bdp-trino-secret",                 name: "Trino" },
  { clientId: "bdp-ranger",                key: "ranger",                secret: "bdp-ranger-secret",                name: "Ranger" },
  { clientId: "bdp-lakekeeper",            key: "lakekeeper",            secret: "bdp-lakekeeper-secret",            name: "Lakekeeper" },
  // ML/security wave: UIs with no native OIDC, fronted by the platform's
  // oauth2-proxy (UiAccessService SSO_PROXY_CLIENT_IDS). The client must
  // exist even before the tool is installed — the proxy is created lazily
  // on the first "Open UI" click.
  { clientId: "bdp-zenml",                 key: "zenml",                 secret: "bdp-zenml-secret",                 name: "ZenML" },
  { clientId: "bdp-feast",                 key: "feast",                 secret: "bdp-feast-secret",                 name: "Feast" },
  { clientId: "bdp-bentoml",               key: "bentoml",               secret: "bdp-bentoml-secret",               name: "BentoML" },
  { clientId: "bdp-falco",                 key: "falco",                 secret: "bdp-falco-secret",                 name: "Falco UI" },
  { clientId: "bdp-kserve",                key: "kserve",                secret: "bdp-kserve-secret",                name: "KServe Models" },
  // QA T001: remaining tools (native OIDC for OpenMetadata & OpenBao;
  // oauth2-proxy for ClickHouse & OpenSearch Dashboards).
  { clientId: "bdp-openmetadata",          key: "openmetadata",          secret: "bdp-openmetadata-secret",          name: "OpenMetadata" },
  { clientId: "bdp-clickhouse",            key: "clickhouse",            secret: "bdp-clickhouse-secret",            name: "ClickHouse" },
  { clientId: "bdp-opensearch-dashboards", key: "opensearch-dashboards", secret: "bdp-opensearch-dashboards-secret", name: "OpenSearch Dashboards" },
  { clientId: "bdp-openbao",               key: "openbao",               secret: "bdp-openbao-secret",               name: "OpenBao" },
];

function buildToolRedirectUris(serverIp, key) {
  const isRawIp = /^\d{1,3}(\.\d{1,3}){3}$/.test(serverIp);
  const host = isRawIp ? `${key}.${serverIp}.nip.io` : `${key}.${serverIp}`;
  return [
    `http://${serverIp}:*`,
    `https://${serverIp}:*`,
    `https://${host}/*`,
    `http://${host}/*`,
  ];
}

// ── Helpers ─────────────────────────────────────────────────────────────
function log(msg) { console.log(`\x1b[36m[BDP]\x1b[0m ${msg}`); }
function ok(msg)  { console.log(`\x1b[32m  ✓\x1b[0m ${msg}`); }
function warn(msg){ console.log(`\x1b[33m  ⚠\x1b[0m ${msg}`); }
function fail(msg){ console.log(`\x1b[31m  ✗\x1b[0m ${msg}`); }

function httpRequest(url, options = {}, body = null) {
  return new Promise((resolve, reject) => {
    const mod = url.startsWith("https") ? https : http;
    const req = mod.request(url, options, (res) => {
      let data = "";
      res.on("data", (chunk) => (data += chunk));
      res.on("end", () => resolve({ status: res.statusCode, body: data }));
    });
    req.on("error", reject);
    // No request may hang forever: without this, one stalled connection
    // swallows a whole wait loop's budget and reports nothing.
    req.setTimeout(options.timeout || 15000, () =>
      req.destroy(new Error(`timeout after ${options.timeout || 15000}ms`)));
    if (body) req.write(typeof body === "string" ? body : JSON.stringify(body));
    req.end();
  });
}

async function kcPost(path, token, payload) {
  const url = `${KC_BASE}${path}`;
  return httpRequest(url, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
  }, JSON.stringify(payload));
}

async function kcPut(path, token, payload) {
  const url = `${KC_BASE}${path}`;
  return httpRequest(url, {
    method: "PUT",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
  }, JSON.stringify(payload));
}

async function kcDelete(path, token, payload) {
  const url = `${KC_BASE}${path}`;
  return httpRequest(url, {
    method: "DELETE",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
  }, payload === undefined ? null : JSON.stringify(payload));
}

async function kcGet(path, token) {
  const url = `${KC_BASE}${path}`;
  return httpRequest(url, {
    method: "GET",
    headers: { Authorization: `Bearer ${token}` },
  });
}

// Set a user's password via a DEDICATED reset-password call, and clear any
// required actions. Some Keycloak builds silently ignore a password supplied
// inline in the POST /users create body, which leaves the user existing but
// unable to log in ("Invalid user credentials"). Setting it explicitly here
// works across all Keycloak versions. (Verified on a fresh AKS 2026-07-25.)
async function setUserPassword(token, username, password, api = { kcGet, kcPut }) {
  const listRes = await api.kcGet(
    `/admin/realms/${KC_REALM}/users?username=${encodeURIComponent(username)}&exact=true`,
    token
  );
  let user = null;
  try { user = JSON.parse(listRes.body)[0]; } catch { /* fallthrough */ }
  if (!user || !user.id) { warn(`Could not find user '${username}' to set password`); return; }
  await api.kcPut(`/admin/realms/${KC_REALM}/users/${user.id}`, token, {
    enabled: true,
    requiredActions: [],
  });
  const res = await api.kcPut(
    `/admin/realms/${KC_REALM}/users/${user.id}/reset-password`,
    token,
    { type: "password", value: password, temporary: false }
  );
  if (res.status === 204) ok(`Password set for '${username}'`);
  else warn(`reset-password for '${username}': ${res.status} ${res.body}`);
}

// Reconcile a seeded user's BDP realm roles to match SEED_USER_ROLES[username].
// BDP roles outside that list are removed, so installs seeded before role
// narrowing are corrected on the next run with no manual step. Only BDP_ROLES
// are managed here; other realm roles (default-roles-*, domain roles, ...) are
// left untouched.
async function assignRoles(token, username, api = { kcGet, kcPost, kcDelete }) {
  const wanted = SEED_USER_ROLES[username] || [];
  const listRes = await api.kcGet(
    `/admin/realms/${KC_REALM}/users?username=${encodeURIComponent(username)}&exact=true`,
    token
  );
  if (listRes.status !== 200) return;
  const users = JSON.parse(listRes.body);
  if (users.length === 0) return;
  const userId = users[0].id;
  const mappingPath = `/admin/realms/${KC_REALM}/users/${userId}/role-mappings/realm`;

  const currentRes = await api.kcGet(mappingPath, token);
  if (currentRes.status === 200) {
    const extra = JSON.parse(currentRes.body).filter(
      (r) => BDP_ROLES.includes(r.name) && !wanted.includes(r.name)
    );
    if (extra.length > 0) {
      const delRes = await api.kcDelete(mappingPath, token, extra);
      if (delRes.status === 204) {
        ok(`Removed BDP roles from '${username}': ${extra.map((r) => r.name).join(", ")}`);
      } else {
        fail(`Removing roles from '${username}': ${delRes.status} ${delRes.body}`);
      }
    }
  } else {
    warn(`Could not read roles of '${username}': ${currentRes.status}`);
  }

  for (const roleName of wanted) {
    const roleGetRes = await api.kcGet(
      `/admin/realms/${KC_REALM}/roles/${roleName}`,
      token
    );
    if (roleGetRes.status === 200) {
      const roleObj = JSON.parse(roleGetRes.body);
      await api.kcPost(mappingPath, token, [roleObj]);
    }
  }
  ok(`BDP roles of '${username}': ${wanted.join(", ")}`);
}

// Idempotently seed all persona accounts and reconcile their BDP realm roles.
// Existing users' passwords are never modified on re-runs.
// Env var that sets a seeded user's initial password, e.g.
// BDP_SEED_PASSWORD_ANALYST. Only used for users without a default password.
function seedPasswordEnv(username) {
  return `BDP_SEED_PASSWORD_${username.toUpperCase()}`;
}

// Initial password for a seeded user: its default (admin/engineer), else the
// env var above, else a random one. A random password is never logged; an admin
// sets a new one when the account is needed.
function seedPassword(user, env = process.env) {
  if (user.password) return user.password;
  return env[seedPasswordEnv(user.username)] || crypto.randomBytes(24).toString("base64url");
}

async function seedPersonaUsers(token, api = { kcGet, kcPost, kcPut, kcDelete }) {
  for (const user of SEED_USERS) {
    const password = seedPassword(user);
    const userRes = await api.kcPost(`/admin/realms/${KC_REALM}/users`, token, {
      username: user.username,
      enabled: true,
      emailVerified: true,
      email: user.email,
      firstName: user.firstName,
      lastName: user.lastName,
      credentials: [{ type: "password", value: password, temporary: false }],
    });
    if (userRes.status === 201) {
      const source = user.password
        ? `password: ${user.password}`
        : process.env[seedPasswordEnv(user.username)]
          ? `password from ${seedPasswordEnv(user.username)}`
          : "random password, not shown - reset it in Keycloak to use this account";
      ok(`User '${user.username}' created (${source})`);
      // Only on creation: some Keycloak builds ignore credentials in the
      // create body, so assert the password once. An EXISTING user's
      // password is never touched — re-runs must be credential-neutral,
      // or every upgrade resets live passwords to the known default.
      await setUserPassword(token, user.username, password, api);
    } else if (userRes.status === 409) {
      ok(`User '${user.username}' already exists (password left unchanged)`);
    } else {
      fail(`User '${user.username}' creation: ${userRes.status} ${userRes.body}`);
    }
    await assignRoles(token, user.username, api);
  }
}

// ── 1. PostgreSQL ───────────────────────────────────────────────────────
function setupDatabases() {
  log("Setting up PostgreSQL databases...");
  const env = { ...process.env, PGPASSWORD: PG_PASS };
  const psql = `psql -h ${PG_HOST} -p ${PG_PORT} -U ${PG_USER}`;

  try {
    execSync(`${psql} -c "SELECT 1"`, { env, stdio: "pipe" });
    ok("PostgreSQL is reachable");
  } catch {
    fail("Cannot connect to PostgreSQL — is it running?");
    return false;
  }

  for (const db of DATABASES) {
    try {
      const exists = execSync(
        `${psql} -tAc "SELECT 1 FROM pg_database WHERE datname='${db}'"`,
        { env, stdio: "pipe" }
      ).toString().trim();

      if (exists === "1") {
        ok(`${db} (exists)`);
      } else {
        execSync(`${psql} -c "CREATE USER ${db} WITH PASSWORD '${db}';"`, { env, stdio: "pipe" }).toString();
        execSync(`${psql} -c "CREATE DATABASE ${db} OWNER ${db};"`, { env, stdio: "pipe" });
        execSync(`${psql} -d ${db} -c "GRANT ALL ON SCHEMA public TO ${db};"`, { env, stdio: "pipe" });
        ok(`${db} (created)`);
      }
    } catch (e) {
      // user might already exist
      try {
        execSync(`${psql} -c "CREATE DATABASE ${db};"`, { env, stdio: "pipe" });
        ok(`${db} (created, user may already exist)`);
      } catch {
        ok(`${db} (already exists)`);
      }
    }
  }
  return true;
}

// ── 2. Keycloak ─────────────────────────────────────────────────────────
async function waitForKeycloak(maxWait = Number(process.env.KC_WAIT_SECS) || 60) {
  log(`Waiting for Keycloak at ${KC_BASE}...`);
  const start = Date.now();
  let last = "no attempt yet";
  let lastReport = start;
  while (Date.now() - start < maxWait * 1000) {
    try {
      const res = await httpRequest(`${KC_BASE}/realms/master`, { method: "GET", timeout: 10000 });
      if (res.status === 200) { ok("Keycloak is ready"); return true; }
      last = `HTTP ${res.status}`;
    } catch (e) {
      // Keep the reason: a bare "not ready" hid why Node failed where curl
      // (the k8s seed entrypoint.sh) had just succeeded against the same URL.
      last = `${e.code || "error"}: ${e.message}`;
    }
    if (Date.now() - lastReport >= 15000) {
      console.log(`  ... still waiting (${Math.round((Date.now() - start) / 1000)}s, last: ${last})`);
      lastReport = Date.now();
    }
    await new Promise((r) => setTimeout(r, 2000));
  }
  fail(`Keycloak not ready after ${maxWait}s (last: ${last})`);
  return false;
}

async function getAdminToken() {
  const body = new URLSearchParams({
    grant_type: "password",
    client_id: "admin-cli",
    username: KC_ADMIN,
    password: KC_PASS,
  }).toString();

  const res = await httpRequest(
    `${KC_BASE}/realms/master/protocol/openid-connect/token`,
    { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" } },
    body
  );

  if (res.status !== 200) {
    fail(`Failed to get admin token: ${res.status} ${res.body}`);
    return null;
  }
  const token = JSON.parse(res.body).access_token;
  ok("Got admin token");
  return token;
}

// Create a client, or — when it already exists — update it in place so that
// redirect URIs / secrets track SERVER_IP across re-runs and server moves.
async function upsertClient(token, config) {
  const createRes = await kcPost(`/admin/realms/${KC_REALM}/clients`, token, config);
  if (createRes.status === 201) return "created";
  if (createRes.status !== 409) return `error ${createRes.status}: ${createRes.body}`;

  const listRes = await kcGet(
    `/admin/realms/${KC_REALM}/clients?clientId=${encodeURIComponent(config.clientId)}`,
    token
  );
  if (listRes.status !== 200) return `lookup failed: ${listRes.status}`;
  const existing = JSON.parse(listRes.body)[0];
  if (!existing) return "lookup failed: not found after 409";

  const updateRes = await kcPut(
    `/admin/realms/${KC_REALM}/clients/${existing.id}`,
    token,
    { ...config, id: existing.id }
  );
  return updateRes.status === 204 ? "updated" : `update failed: ${updateRes.status}`;
}

async function setupKeycloak() {
  log("Setting up Keycloak...");
  if (!(await waitForKeycloak())) return false;

  const token = await getAdminToken();
  if (!token) return false;

  // Create realm
  const realmRes = await kcPost("/admin/realms", token, {
    realm: KC_REALM,
    enabled: true,
    // No self-registration: a self-registered user gets no BDP role and lands
    // on the UI's "Access denied" page. Admins create accounts instead.
    registrationAllowed: false,
    loginWithEmailAllowed: true,
    duplicateEmailsAllowed: false,
    resetPasswordAllowed: true,
    editUsernameAllowed: false,
    bruteForceProtected: true,
  });
  if (realmRes.status === 201) {
    ok(`Realm '${KC_REALM}' created`);
  } else if (realmRes.status === 409) {
    ok(`Realm '${KC_REALM}' already exists`);
  } else {
    fail(`Realm creation: ${realmRes.status} ${realmRes.body}`);
  }

  // Disable SSL requirement for bdp realm (allows HTTP from external IPs).
  // registrationAllowed is repeated here because realm creation 409s on an
  // existing realm, and installs seeded before this change had it enabled.
  const sslRes = await kcPut(`/admin/realms/${KC_REALM}`, token, {
    sslRequired: "none",
    registrationAllowed: false,
  });
  if (sslRes.status === 204) {
    ok("SSL requirement disabled for bdp realm");
  } else {
    warn(`SSL disable: ${sslRes.status}`);
  }

  // Also disable SSL for master realm
  const masterSslRes = await kcPut("/admin/realms/master", token, {
    sslRequired: "none",
  });
  if (masterSslRes.status === 204) {
    ok("SSL requirement disabled for master realm");
  } else {
    warn(`Master SSL disable: ${masterSslRes.status}`);
  }

  // Create/refresh public client (bdp-ui) — upserted so redirect URIs follow
  // SERVER_IP when the platform is redeployed on a different host.
  const uiResult = await upsertClient(token, {
    clientId: KC_CLIENT_ID,
    publicClient: true,
    enabled: true,
    directAccessGrantsEnabled: true,
    standardFlowEnabled: true,
    implicitFlowEnabled: false,
    redirectUris: [
      `${UI_ORIGIN}/*`,
      "http://localhost:3000/*",
    ],
    webOrigins: [
      UI_ORIGIN,
      "http://localhost:3000",
      "+",
    ],
    attributes: {
      "pkce.code.challenge.method": "S256",
    },
  });
  if (uiResult === "created" || uiResult === "updated") {
    ok(`Client '${KC_CLIENT_ID}' ${uiResult}`);
  } else {
    fail(`Client '${KC_CLIENT_ID}': ${uiResult}`);
  }

  // Create/refresh service-account client (bdp-platform) for backend services
  const svcResult = await upsertClient(token, {
    clientId: "bdp-platform",
    publicClient: false,
    enabled: true,
    secret: "bdp-platform-secret",
    serviceAccountsEnabled: true,
    directAccessGrantsEnabled: true,
    standardFlowEnabled: false,
  });
  if (svcResult === "created" || svcResult === "updated") {
    ok(`Client 'bdp-platform' (service account) ${svcResult}`);
  } else {
    warn(`Service client: ${svcResult}`);
  }

  // ── Tool OIDC clients (SSO for installed data tools) ──────────────────
  // Secrets default to bdp-<tool>-secret but are overridable per client via an
  // env var (BDP_<TOOL>_CLIENT_SECRET) so production can inject strong, rotated
  // secrets without code changes. The SAME value must be given to
  // bdp-service-manager (bdp.keycloak.tool-secrets.<tool>) so the injected
  // chart OIDC config matches what Keycloak expects.
  const toolSecret = (tool, fallback) =>
    process.env[`BDP_${tool.toUpperCase().replace(/-/g, "_")}_CLIENT_SECRET`] || fallback;

  // Scope redirects to THIS server's host rather than the wildcard "*" (which
  // is an open redirect), covering both deployment models:
  //   VM offer  — tools served at http(s)://<host>:<nodePort>/...  (host:port)
  //   K8s offer — tools served at http(s)://<tool>.<host>/...      (subdomain,
  //               IngressManager: <service>.<externalHost>, or
  //               <service>.<ip>.nip.io when the host is a raw IP)
  //
  // Keycloak only honours "*" as a trailing PREFIX wildcard: it STORES
  // "https://*.<host>/*" without complaint but then compares "https://*.<host>/"
  // literally, so it never matched a single tool subdomain ("Invalid parameter:
  // redirect_uri" on MinIO SSO at bdp-mtn). Each tool's own subdomain is
  // therefore listed explicitly, for both schemes: the scheme the tool sees
  // depends on whether its ingress got TLS (IngressManager tls-issuer/secret).
  const toolRedirectUris = (key) => buildToolRedirectUris(SERVER_IP, key);

  for (const tc of TOOL_CLIENTS) {
    const tcResult = await upsertClient(token, {
      clientId: tc.clientId,
      name: tc.name,
      publicClient: false,
      enabled: true,
      secret: toolSecret(tc.key, tc.secret),
      standardFlowEnabled: true,
      directAccessGrantsEnabled: true,
      serviceAccountsEnabled: tc.clientId === "bdp-lakekeeper" || tc.clientId === "bdp-trino",
      redirectUris: toolRedirectUris(tc.key),
      webOrigins: ["+"],
    });
    if (tcResult === "created" || tcResult === "updated") {
      ok(`Client '${tc.clientId}' (${tc.name} OIDC) ${tcResult}`);
    } else {
      warn(`Client '${tc.clientId}': ${tcResult}`);
    }
  }

  // ── Grafana OIDC client (Task E3: same-origin Grafana behind the gateway) ─
  // Unlike TOOL_CLIENTS above, Grafana is served same-origin under this
  // server's own domain (https://<host>/grafana, via the gateway's
  // Path=/grafana/** route — see bdp-gateway/application.yml), not a
  // per-tool subdomain/port, so it gets one exact redirect path rather than
  // the wildcard host:port/subdomain patterns those tools need. client_id is
  // "grafana" (not "bdp-<tool>") and the secret must match
  // grafanaOAuth.clientSecret in bdp-marketplace-k8s/charts/bdp/values.yaml
  // (the bdp-grafana-oauth Secret Grafana reads GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET
  // from). role_attribute_path in that same OIDC config reads
  // realm_access.roles directly against the 'admin' realm role created below
  // — no separate client role mapping needed.
  const grafanaSecret = process.env.BDP_GRAFANA_CLIENT_SECRET || "bdp-grafana-secret";
  const grafanaResult = await upsertClient(token, {
    clientId: "grafana",
    name: "Grafana",
    publicClient: false,
    enabled: true,
    secret: grafanaSecret,
    standardFlowEnabled: true,
    directAccessGrantsEnabled: false,
    serviceAccountsEnabled: false,
    redirectUris: [
      `http://${SERVER_IP}/grafana/login/generic_oauth`,
      `https://${SERVER_IP}/grafana/login/generic_oauth`,
      `http://${SERVER_IP}:3000/grafana/login/generic_oauth`,
      `https://${SERVER_IP}:3000/grafana/login/generic_oauth`,
    ],
    webOrigins: ["+"],
  });
  if (grafanaResult === "created" || grafanaResult === "updated") {
    ok(`Client 'grafana' (Grafana OIDC) ${grafanaResult}`);
  } else {
    warn(`Client 'grafana': ${grafanaResult}`);
  }

  // Audience mapper for proxies that check Keycloak roles. Those run
  // oauth2-proxy's keycloak-oidc provider (UiAccessService: Ranger), which
  // verifies the ACCESS token's audience against its client id. Keycloak
  // does not put the client in "aud" by default (only "account"), so the
  // login callback failed with a 500 before this.
  for (const clientId of ["bdp-ranger"]) {
    const listRes = await kcGet(`/admin/realms/${KC_REALM}/clients?clientId=${clientId}`, token);
    if (listRes.status !== 200) continue;
    const clients = JSON.parse(listRes.body);
    if (clients.length === 0) continue;
    const audRes = await kcPost(
      `/admin/realms/${KC_REALM}/clients/${clients[0].id}/protocol-mappers/models`,
      token,
      {
        name: `${clientId}-audience`,
        protocol: "openid-connect",
        protocolMapper: "oidc-audience-mapper",
        config: {
          "included.client.audience": clientId,
          "id.token.claim": "false",
          "access.token.claim": "true",
        },
      }
    );
    if (audRes.status === 201) ok(`Audience mapper added to '${clientId}'`);
    else if (audRes.status === 409) ok(`Audience mapper on '${clientId}' exists`);
    else warn(`Audience mapper on '${clientId}': ${audRes.status}`);
  }

  // Create realm roles
  for (const role of BDP_ROLES) {
    const roleRes = await kcPost(`/admin/realms/${KC_REALM}/roles`, token, {
      name: role,
      description: `BDP ${role.replace("bdp-", "")} role`,
    });
    if (roleRes.status === 201) ok(`Role '${role}' created`);
    else if (roleRes.status === 409) ok(`Role '${role}' exists`);
    else warn(`Role '${role}': ${roleRes.status}`);
  }

  await configureMinioPolicyMapper(token);

  await seedPersonaUsers(token);

  return true;
}

// ── Main ────────────────────────────────────────────────────────────────
async function main() {
  if (!SERVER_IP) {
    console.error(
      "\x1b[31m  ✗\x1b[0m SERVER_IP is required (the browser-facing IP/host of " +
      "this server).\n    Re-run as: SERVER_IP=<public-ip> node setup-server.js\n" +
      "    Refusing to continue — a wrong IP would rewrite Keycloak redirect " +
      "URIs and break every user's login."
    );
    process.exit(1);
  }

  console.log("\n╔══════════════════════════════════════╗");
  console.log("║      BDP Server Setup Script         ║");
  console.log("╚══════════════════════════════════════╝\n");

  log(`Server IP: ${SERVER_IP}`);
  log(`PostgreSQL: ${PG_HOST}:${PG_PORT}`);
  log(`Keycloak: ${KC_BASE}\n`);

  const pgOk = setupDatabases();
  console.log();

  const kcOk = await setupKeycloak();
  console.log();

  // Summary
  console.log("══════════════════════════════════════");
  log("Summary:");
  if (pgOk) ok(`${DATABASES.length} databases ready`);
  else fail("PostgreSQL setup had issues");
  if (kcOk) {
    ok("Keycloak realm 'bdp' ready");
    ok("Client 'bdp-ui' ready");
    ok("Tool OIDC clients: nifi, airflow, superset, minio, kafka-ui, jupyterhub, mlflow, trino, ranger, lakekeeper");
    ok("Client 'grafana' ready (same-origin SSO behind the gateway)");
    ok(`Users: ${SEED_USERS.filter((u) => u.password).map((u) => `${u.username}/${u.password}`).join(", ")}`);
    ok(`Users without a default password: ${SEED_USERS.filter((u) => !u.password).map((u) => u.username).join(", ")}`);
    console.log();
    log("Keycloak admin console:");
    console.log(`  ${KC_BASE}/admin/master/console/`);
    log("OIDC discovery:");
    console.log(`  ${KC_BASE}/realms/bdp/.well-known/openid-configuration`);
  } else {
    fail("Keycloak setup had issues");
  }
  console.log("══════════════════════════════════════\n");

  // Exit non-zero on any failure. Exiting 0 here let the k8s seed's
  // entrypoint.sh carry on into the password reset against a realm that was
  // never created, which died with a misleading `jq: Cannot index object`.
  if (!pgOk || !kcOk) process.exitCode = 1;
}

if (require.main === module) {
  main().catch((e) => { fail(e.message); process.exit(1); });
}

module.exports = {
  BDP_ROLES,
  SEED_USERS,
  SEED_USER_ROLES,
  MINIO_ROLE_POLICY_MAP,
  MINIO_POLICY_MAPPER,
  TOOL_CLIENTS,
  buildToolRedirectUris,
  seedPassword,
  setUserPassword,
  assignRoles,
  seedPersonaUsers,
  configureMinioPolicyMapper,
};
