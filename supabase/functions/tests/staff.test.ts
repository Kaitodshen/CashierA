import { strict as assert } from 'node:assert';
import { test } from 'node:test';

import { type InviteInput, inviteStaff, type StaffDb } from '../_shared/staff.ts';

const EMP_ID = '00000000-0000-4000-8000-0000000000e1';

/** Records what the handler asked for; failures are scripted per test. */
class FakeStaffDb implements StaffDb {
  invites: Array<{ email: string; redirectTo: string; fullName?: string }> = [];
  links: Array<[string, string, string]> = [];
  deletedUsers: string[] = [];
  resentAudits: Array<[string, string]> = [];
  prepareError: Error | null = null;
  resend = false;
  inviteError: Error | null = null;
  linkError: Error | null = null;

  async prepareAsCaller(_id: string, _email: string): Promise<{ resend: boolean }> {
    if (this.prepareError) throw this.prepareError;
    return { resend: this.resend };
  }

  async invite(email: string, redirectTo: string, fullName?: string): Promise<{ userId: string }> {
    if (this.inviteError) throw this.inviteError;
    this.invites.push({ email, redirectTo, fullName });
    return { userId: 'user-1' };
  }

  async link(id: string, userId: string, email: string): Promise<void> {
    if (this.linkError) throw this.linkError;
    this.links.push([id, userId, email]);
  }

  async deleteUser(userId: string): Promise<void> {
    this.deletedUsers.push(userId);
  }

  async auditResend(id: string, email: string): Promise<void> {
    this.resentAudits.push([id, email]);
  }
}

const coded = (code: string) => Object.assign(new Error(code), { code });
const deps = (db: FakeStaffDb, siteUrl = 'https://bo.example') => ({ db, siteUrl });
const input: InviteInput = { employee_id: EMP_ID, email: 'fitri@toko.id' };

test('a missing email or invalid input types/UUID are refused before anything else', async () => {
  const db = new FakeStaffDb();
  for (const bad of [
    { employee_id: EMP_ID, email: '' },
    { employee_id: 'emp-1', email: 'fitri@toko.id' },
    { employee_id: 123, email: 'fitri@toko.id' },
    { employee_id: EMP_ID, email: 'fitri@toko.id', full_name: 'x'.repeat(121) },
    { employee_id: EMP_ID, email: 'fitri@toko.id', full_name: 42 },
    null,
    [],
  ]) {
    const r = await inviteStaff(bad, deps(db));
    assert.equal(r.status, 400);
    assert.deepEqual(r.body, { error: 'invalid_input' });
  }
  assert.equal(db.invites.length, 0);
});

test('no permission: nothing is sent and nothing is linked', async () => {
  const db = new FakeStaffDb();
  db.prepareError = coded('permission_denied');
  const r = await inviteStaff(input, deps(db));
  assert.equal(r.status, 403);
  assert.deepEqual(r.body, { error: 'permission_denied' });
  assert.equal(db.invites.length, 0);
  assert.equal(db.links.length, 0);
});

test('an already linked or inactive employee is a conflict; rate limit is 429; unknown DB errors are sanitized', async () => {
  const db = new FakeStaffDb();
  db.prepareError = coded('already_linked');
  assert.equal((await inviteStaff(input, deps(db))).status, 409);

  db.prepareError = coded('employee_inactive');
  const inactive = await inviteStaff(input, deps(db));
  assert.equal(inactive.status, 409);
  assert.deepEqual(inactive.body, { error: 'employee_inactive' });

  db.prepareError = coded('rate_limited');
  const limited = await inviteStaff(input, deps(db));
  assert.equal(limited.status, 429);
  assert.deepEqual(limited.body, { error: 'rate_limited' });

  db.prepareError = coded('42P01');
  const internal = await inviteStaff(input, deps(db));
  assert.equal(internal.status, 500);
  assert.deepEqual(internal.body, { error: 'invite_prepare_failed' });
});

test('invalid or missing SITE_URL returns 503 without sending invite', async () => {
  const db = new FakeStaffDb();
  for (const badSite of ['', 'http://bo.example', 'https://bo.example?x=1', 'javascript:alert(1)']) {
    const r = await inviteStaff(input, deps(db, badSite));
    assert.equal(r.status, 503);
    assert.deepEqual(r.body, { error: 'invite_not_configured' });
  }
  assert.equal(db.invites.length, 0);

  const localOk = await inviteStaff(input, deps(db, 'http://127.0.0.1:3000/'));
  assert.equal(localOk.status, 200);
  assert.equal(db.invites[0].redirectTo, 'http://127.0.0.1:3000/#/admin/set-password');
});

test('an email the auth server already knows is email_taken, and nothing is linked', async () => {
  const db = new FakeStaffDb();
  db.inviteError = new Error('A user with this email address has already been registered');
  const r = await inviteStaff(input, deps(db));
  assert.equal(r.status, 409);
  assert.deepEqual(r.body, { error: 'email_taken' });
  assert.equal(db.links.length, 0);
});

test('a first invitation is sent to the set-password page, sanitizes control chars, and links', async () => {
  const db = new FakeStaffDb();
  const r = await inviteStaff({ ...input, full_name: '  Fitri\r\nAdmin\x00 ' }, deps(db));
  assert.equal(r.status, 200);
  assert.deepEqual(r.body, { ok: true });
  assert.deepEqual(db.invites, [
    { email: 'fitri@toko.id', redirectTo: 'https://bo.example/#/admin/set-password', fullName: 'FitriAdmin' },
  ]);
  assert.deepEqual(db.links, [[EMP_ID, 'user-1', 'fitri@toko.id']]);
});

test('link failure deletes the orphaned auth user and reports error', async () => {
  const db = new FakeStaffDb();
  db.linkError = coded('already_linked');
  const r = await inviteStaff(input, deps(db));
  assert.equal(r.status, 409);
  assert.deepEqual(r.body, { error: 'already_linked' });
  assert.deepEqual(db.deletedUsers, ['user-1']);

  db.deletedUsers = [];
  db.linkError = coded('unexpected_db_err');
  const r2 = await inviteStaff(input, deps(db));
  assert.equal(r2.status, 502);
  assert.deepEqual(r2.body, { error: 'link_failed' });
  assert.deepEqual(db.deletedUsers, ['user-1']);
});

test('a resend invites again, audits resend, and does not link again', async () => {
  const db = new FakeStaffDb();
  db.resend = true;
  const r = await inviteStaff(input, deps(db));
  assert.equal(r.status, 200);
  assert.equal(db.invites.length, 1);
  assert.equal(db.links.length, 0);
  assert.deepEqual(db.resentAudits, [[EMP_ID, 'fitri@toko.id']]);
});
