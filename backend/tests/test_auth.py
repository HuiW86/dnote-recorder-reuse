"""K1 accounts (prd.md §7.1, §7.2): SMS login, email sign-up, passwords, refresh rotation."""

import asyncio

from conftest import bearer
from sqlalchemy import text

from revive_api.accounts import end_sign_in, rotate
from revive_api.security import sha256_hex


async def test_sms_login_creates_the_account_once(h):
    sent = await h.http.post("/v1/auth/sms/send", json={"phone": "+86 138-1234-5678"})
    assert sent.status_code == 202 and sent.json() == {"resend_after_seconds": 60}
    assert h.sms.sent[-1][:2] == ("+8613812345678", "sms_login")
    first = await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": h.sms.last("+8613812345678")})
    assert first.status_code == 200
    body = first.json()
    assert body["token_type"] == "bearer" and body["expires_in"] == 900
    assert body["user"]["phone"] == "+8613812345678" and body["user"]["has_password"] is False
    h.clock.advance(seconds=61)
    again = await h.sms_login("13812345678")
    assert again["user"]["id"] == body["user"]["id"]
    assert await h.count("users") == 1


async def test_only_mainland_mobile_numbers(h):
    for phone in ["12345", "+14155550123", "1381234567x"]:
        reply = await h.http.post("/v1/auth/sms/send", json={"phone": phone})
        assert reply.status_code == 422 and reply.json()["error"]["code"] == "invalid_phone"
    assert h.sms.sent == []


async def test_codes_are_throttled(h):
    phone = {"phone": "13812345678"}
    assert (await h.http.post("/v1/auth/sms/send", json=phone)).status_code == 202
    soon = await h.http.post("/v1/auth/sms/send", json=phone)
    assert soon.status_code == 429
    assert soon.json()["error"] == {
        "code": "code_too_frequent",
        "message": "验证码发得太频繁，请 60 秒后再试",
        "retryable": True,
    }
    for _ in range(9):
        h.clock.advance(seconds=61)
        assert (await h.http.post("/v1/auth/sms/send", json=phone)).status_code == 202
    h.clock.advance(seconds=61)
    capped = await h.http.post("/v1/auth/sms/send", json=phone)
    assert capped.status_code == 429 and capped.json()["error"]["code"] == "code_daily_limit"
    h.clock.advance(days=1)
    assert (await h.http.post("/v1/auth/sms/send", json=phone)).status_code == 202


async def test_wrong_codes_count_even_though_the_request_fails(h):
    await h.http.post("/v1/auth/sms/send", json={"phone": "13812345678"})
    right = h.sms.last("+8613812345678")
    wrong = "000000" if right != "000000" else "111111"
    for _ in range(5):
        reply = await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": wrong})
        assert reply.status_code == 400 and reply.json()["error"]["code"] == "code_invalid"
    # The attempts were committed despite the errors, so even the right code is now refused.
    locked = await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": right})
    assert locked.status_code == 429 and locked.json()["error"]["code"] == "code_attempts_exceeded"
    assert await h.count("users") == 0


async def test_codes_expire_and_work_once(h):
    await h.http.post("/v1/auth/sms/send", json={"phone": "13812345678"})
    code = h.sms.last("+8613812345678")
    h.clock.advance(seconds=601)
    late = await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": code})
    assert late.json()["error"]["code"] == "code_expired"
    await h.http.post("/v1/auth/sms/send", json={"phone": "13812345678"})
    fresh = h.sms.last("+8613812345678")
    assert (await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": fresh})).status_code == 200
    reused = await h.http.post("/v1/auth/sms/login", json={"phone": "13812345678", "code": fresh})
    assert reused.json()["error"]["code"] == "code_invalid"


async def test_a_failing_sms_provider_stores_no_code(h):
    h.sms.fail = True
    reply = await h.http.post("/v1/auth/sms/send", json={"phone": "13812345678"})
    assert reply.status_code == 502 and reply.json()["error"] == {
        "code": "code_send_failed",
        "message": "验证码发送失败，请稍后再试",
        "retryable": True,
    }
    assert await h.count("verification_codes") == 0
    h.sms.fail = False
    assert (await h.http.post("/v1/auth/sms/send", json={"phone": "13812345678"})).status_code == 202


async def test_email_sign_up_verify_and_password_login(h):
    reg = await h.http.post("/v1/auth/email/register", json={"email": "Ann@Example.com", "password": "first password"})
    assert reg.status_code == 202
    # Registering again before verifying replaces the password and sends a new code.
    h.clock.advance(seconds=61)
    await h.http.post("/v1/auth/email/register", json={"email": "ann@example.com", "password": "second password"})
    early = await h.http.post(
        "/v1/auth/password/login", json={"email": "ann@example.com", "password": "second password"}
    )
    assert early.status_code == 403 and early.json()["error"]["code"] == "email_not_verified"
    verified = await h.http.post(
        "/v1/auth/email/verify",
        json={"email": "ann@example.com", "code": h.email.last("ann@example.com"), "password": "second password"},
    )
    assert verified.status_code == 200 and verified.json()["user"]["email_verified"] is True
    ok = await h.http.post("/v1/auth/password/login", json={"email": "ANN@example.com", "password": "second password"})
    assert ok.status_code == 200
    old = await h.http.post("/v1/auth/password/login", json={"email": "ann@example.com", "password": "first password"})
    unknown = await h.http.post("/v1/auth/password/login", json={"email": "nobody@example.com", "password": "x"})
    assert old.status_code == unknown.status_code == 401
    assert old.json() == unknown.json()
    taken = await h.http.post("/v1/auth/email/register", json={"email": "ann@example.com", "password": "another one"})
    assert taken.status_code == 409 and taken.json()["error"]["code"] == "email_taken"


async def test_resend_keeps_the_latest_password(h):
    """#171: phone A registers with password A, phone B re-registers with password B; A then asks
    for a new code. The code arrives, the password stays B."""
    email = "c@example.com"
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "password A"})
    h.clock.advance(seconds=61)
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "password B"})
    soon = await h.http.post("/v1/auth/email/resend", json={"email": email})
    assert soon.status_code == 429 and soon.json()["error"]["code"] == "code_too_frequent"
    h.clock.advance(seconds=61)
    resent = await h.http.post("/v1/auth/email/resend", json={"email": "C@Example.com"})
    assert resent.status_code == 202 and resent.json() == {"resend_after_seconds": 60}
    assert [t for t, purpose, _ in h.email.sent if purpose == "email_verify"] == [email] * 3
    verified = await h.http.post(
        "/v1/auth/email/verify", json={"email": email, "code": h.email.last(email), "password": "password B"}
    )
    assert verified.status_code == 200
    login_b = await h.http.post("/v1/auth/password/login", json={"email": email, "password": "password B"})
    login_a = await h.http.post("/v1/auth/password/login", json={"email": email, "password": "password A"})
    assert login_b.status_code == 200 and login_a.status_code == 401


async def test_a_code_does_not_switch_on_a_password_set_by_someone_else(h):
    """#175 review: the owner registers, someone else registers the same address with their own
    password, the owner resends and types the code. Not verified: the owner registers again."""
    email = "e@example.com"
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "owner password"})
    h.clock.advance(seconds=61)
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "other password"})
    h.clock.advance(seconds=61)
    await h.http.post("/v1/auth/email/resend", json={"email": email})
    code = h.email.last(email)
    refused = await h.http.post(
        "/v1/auth/email/verify", json={"email": email, "code": code, "password": "owner password"}
    )
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "password_changed"
    other = await h.http.post("/v1/auth/password/login", json={"email": email, "password": "other password"})
    assert other.status_code == 403 and other.json()["error"]["code"] == "email_not_verified"
    h.clock.advance(seconds=61)
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "owner password"})
    verified = await h.http.post(
        "/v1/auth/email/verify", json={"email": email, "code": h.email.last(email), "password": "owner password"}
    )
    assert verified.status_code == 200
    stolen = await h.http.post("/v1/auth/password/login", json={"email": email, "password": "other password"})
    assert stolen.status_code == 401


async def test_codes_asked_for_at_once_send_one_email(h):
    """#175 review: two phones resending at the same moment both passed the throttle."""
    email = "f@example.com"
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "correct horse"})
    h.clock.advance(seconds=61)
    sent_before = len(h.email.sent)
    replies = await asyncio.gather(*(h.http.post("/v1/auth/email/resend", json={"email": email}) for _ in range(4)))
    assert sorted(r.status_code for r in replies) == [202, 429, 429, 429]
    assert len(h.email.sent) == sent_before + 1


async def test_a_failed_email_does_not_tell_who_is_waiting_to_verify(h):
    """#175 review: a 502 only pending accounts got gave them away. Resend and reset/send answer
    the same when the email provider fails, and the code still counts for the throttle."""
    await h.http.post("/v1/auth/email/register", json={"email": "g@example.com", "password": "correct horse"})
    await h.email_account("v@example.com", "correct horse")
    h.clock.advance(seconds=61)
    h.email.fail = True
    pending = await h.http.post("/v1/auth/email/resend", json={"email": "g@example.com"})
    unknown = await h.http.post("/v1/auth/email/resend", json={"email": "ghost@example.com"})
    reset = await h.http.post("/v1/auth/password/reset/send", json={"email": "v@example.com"})
    reset_unknown = await h.http.post("/v1/auth/password/reset/send", json={"email": "ghost2@example.com"})
    assert pending.status_code == unknown.status_code == reset.status_code == reset_unknown.status_code == 202
    assert pending.json() == unknown.json() == reset.json() == reset_unknown.json()
    again = await h.http.post("/v1/auth/email/resend", json={"email": "g@example.com"})
    assert again.status_code == 429 and again.json()["error"]["code"] == "code_too_frequent"


async def test_a_resend_racing_a_verify_sends_nothing_to_a_verified_address(h):
    """#175 review: a resend read 'not verified', waited for the verify to commit, then sent."""
    email = "r@example.com"
    await h.http.post("/v1/auth/email/register", json={"email": email, "password": "correct horse"})
    code = h.email.last(email)
    h.clock.advance(seconds=61)
    sent_before = len(h.email.sent)
    verify, resend = await asyncio.gather(
        h.http.post("/v1/auth/email/verify", json={"email": email, "code": code, "password": "correct horse"}),
        h.http.post("/v1/auth/email/resend", json={"email": email}),
    )
    assert resend.status_code == 202
    if verify.status_code == 200:  # verify went first: the address was verified, nothing is sent
        assert len(h.email.sent) == sent_before
    else:  # resend went first: the new code replaced the one typed
        assert verify.json()["error"]["code"] == "code_invalid" and len(h.email.sent) == sent_before + 1


async def test_resend_looks_the_same_for_unknown_and_verified_addresses(h):
    await h.email_account("d@example.com", "correct horse")
    sent_before = len(h.email.sent)
    unknown = await h.http.post("/v1/auth/email/resend", json={"email": "ghost@example.com"})
    verified = await h.http.post("/v1/auth/email/resend", json={"email": "d@example.com"})
    assert unknown.status_code == verified.status_code == 202 and unknown.json() == verified.json()
    assert len(h.email.sent) == sent_before
    # Still throttled, so the reply time does not tell them apart either.
    again = await h.http.post("/v1/auth/email/resend", json={"email": "ghost@example.com"})
    assert again.status_code == 429 and again.json()["error"]["code"] == "code_too_frequent"


async def test_short_passwords_and_bad_emails_are_refused(h):
    short = await h.http.post("/v1/auth/email/register", json={"email": "a@example.com", "password": "short"})
    bad = await h.http.post("/v1/auth/email/register", json={"email": "not-an-email", "password": "long enough"})
    assert short.status_code == bad.status_code == 422
    assert short.json()["error"]["code"] == "invalid_request"


async def test_password_reset_signs_everyone_out(h):
    account = await h.email_account("b@example.com", "old password")
    unknown = await h.http.post("/v1/auth/password/reset/send", json={"email": "ghost@example.com"})
    known = await h.http.post("/v1/auth/password/reset/send", json={"email": "b@example.com"})
    assert unknown.status_code == known.status_code == 202 and unknown.json() == known.json()
    assert [t for t, purpose, _ in h.email.sent if purpose == "password_reset"] == ["b@example.com"]
    reset = await h.http.post(
        "/v1/auth/password/reset",
        json={"email": "b@example.com", "code": h.email.last("b@example.com"), "new_password": "new password"},
    )
    assert reset.status_code == 204
    stale = await h.http.post("/v1/auth/refresh", json={"refresh_token": account["refresh_token"]})
    assert stale.status_code == 401
    assert (
        await h.http.post("/v1/auth/password/login", json={"email": "b@example.com", "password": "new password"})
    ).status_code == 200
    assert (
        await h.http.post("/v1/auth/password/login", json={"email": "b@example.com", "password": "old password"})
    ).status_code == 401


async def test_refresh_rotates_and_reuse_revokes_the_family(h):
    first = await h.sms_login()
    second = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})
    assert second.status_code == 200
    tokens = second.json()
    assert tokens["refresh_token"] != first["refresh_token"]
    # The spent token shows up again: someone else has it. Both copies stop working.
    reused = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})
    assert reused.status_code == 401 and reused.json()["error"]["code"] == "refresh_reused"
    after = await h.http.post("/v1/auth/refresh", json={"refresh_token": tokens["refresh_token"]})
    assert after.status_code == 401
    # Another sign-in (another family) is untouched.
    other = await h.sms_login()
    assert (await h.http.post("/v1/auth/refresh", json={"refresh_token": other["refresh_token"]})).status_code == 200


async def test_a_retried_refresh_with_an_idempotency_key_is_safe(h):
    first = await h.sms_login()
    headers = {"Idempotency-Key": "refresh-1"}
    one = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]}, headers=headers)
    two = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]}, headers=headers)
    assert one.status_code == two.status_code == 200
    assert one.json() == two.json() and two.headers["idempotent-replayed"] == "true"
    # No reuse was detected: the new token still works.
    assert (
        await h.http.post("/v1/auth/refresh", json={"refresh_token": one.json()["refresh_token"]})
    ).status_code == 200


async def test_refresh_tokens_expire_after_30_days(h):
    tokens = await h.sms_login()
    h.clock.advance(days=30, seconds=1)
    late = await h.http.post("/v1/auth/refresh", json={"refresh_token": tokens["refresh_token"]})
    assert late.status_code == 401 and late.json()["error"]["code"] == "refresh_invalid"


async def test_logout_spends_the_refresh_token(h):
    tokens = await h.sms_login()
    assert (await h.http.post("/v1/auth/logout", json={"refresh_token": tokens["refresh_token"]})).status_code == 204
    assert (await h.http.post("/v1/auth/refresh", json={"refresh_token": tokens["refresh_token"]})).status_code == 401
    assert (await h.http.post("/v1/auth/logout", json={"refresh_token": "never-issued"})).status_code == 204


async def test_logout_with_a_token_replaced_in_flight_ends_the_whole_sign_in(h):
    """#150: the server rotated R1 to R2 but the answer never reached the phone. The user signs
    out, so the phone sends R1. That must end the sign-in R2 belongs to as well."""
    first = await h.sms_login()
    rotated = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})
    assert rotated.status_code == 200
    r2 = rotated.json()["refresh_token"]
    out = await h.http.post("/v1/auth/logout", json={"refresh_token": first["refresh_token"]})
    assert out.status_code == 204
    after = await h.http.post("/v1/auth/refresh", json={"refresh_token": r2})
    assert after.status_code == 401 and after.json()["error"]["code"] == "refresh_invalid"
    # Other sign-ins of the account are untouched.
    other = await h.sms_login()
    assert (await h.http.post("/v1/auth/refresh", json={"refresh_token": other["refresh_token"]})).status_code == 200


async def _until_waiting(h) -> None:
    """Returns once another connection of the test database is blocked on a lock."""
    for _ in range(200):
        async with h.run.engine.connect() as connection:
            waiting = (
                await connection.execute(
                    text(
                        "SELECT count(*) FROM pg_stat_activity"
                        " WHERE wait_event_type = 'Lock' AND datname = current_database()"
                    )
                )
            ).scalar_one()
        if waiting:
            return
        await asyncio.sleep(0.02)
    raise AssertionError("nothing waited on a lock")


async def _live_tokens(h, raw: str) -> int:
    """Unrevoked tokens of the sign-in `raw` belongs to."""
    async with h.run.engine.connect() as connection:
        return (
            await connection.execute(
                text(
                    "SELECT count(*) FROM refresh_tokens WHERE revoked_at IS NULL AND family_id ="
                    " (SELECT family_id FROM refresh_tokens WHERE token_hash = :hash)"
                ),
                {"hash": sha256_hex(raw)},
            )
        ).scalar_one()


async def test_logout_during_a_refresh_of_a_later_token_ends_the_whole_sign_in(h):
    """#150: the phone signs out with R1 (its answer rotating R1 to R2 was lost) while R2, held
    by another copy of the app, is being rotated to R3. Once logout has answered, no token of
    that sign-in may refresh, R3 included; another sign-in of the account is untouched."""
    first = await h.sms_login()
    other = await h.sms_login()
    rotated = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})
    r2 = rotated.json()["refresh_token"]

    async with h.run.sessions() as refreshing:
        r3 = (await rotate(refreshing, h.run, r2)).refresh_token  # R2 locked, R3 not yet committed
        logout = asyncio.create_task(h.http.post("/v1/auth/logout", json={"refresh_token": first["refresh_token"]}))
        await _until_waiting(h)
        await refreshing.commit()
    assert (await logout).status_code == 204

    # Straight after logout, before any token is presented again (presenting a spent one would
    # revoke the family by itself and hide a token that survived): nothing of it is live.
    assert await _live_tokens(h, first["refresh_token"]) == 0
    after = await h.http.post("/v1/auth/refresh", json={"refresh_token": r3})
    assert after.status_code == 401 and after.json()["error"]["code"] == "refresh_invalid"
    assert (await h.http.post("/v1/auth/refresh", json={"refresh_token": other["refresh_token"]})).status_code == 200


async def test_a_refresh_during_logout_gets_no_new_token(h):
    """The other order: logout of the sign-in is under way when R2 is presented. The refresh
    waits for it and is refused, so it cannot hand out a token that outlives the logout."""
    first = await h.sms_login()
    rotated = await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})
    r2 = rotated.json()["refresh_token"]

    async with h.run.sessions() as ending:
        await end_sign_in(ending, h.run, first["refresh_token"])
        refresh = asyncio.create_task(h.http.post("/v1/auth/refresh", json={"refresh_token": r2}))
        await _until_waiting(h)
        await ending.commit()
    after = await refresh
    assert after.status_code == 401 and after.json()["error"]["code"] == "refresh_invalid"
    assert await _live_tokens(h, first["refresh_token"]) == 0


async def test_refreshes_and_logouts_of_one_sign_in_at_once_end_it_without_deadlock(h):
    """Refreshes of later tokens race a logout with the first, again and again: every request
    answers (a deadlock would surface as a 500), and once all are done nothing of the sign-in
    is live while another sign-in of the same account still refreshes."""
    for round in range(15):
        phone = f"138123456{round:02d}"  # one account a round, under the daily code limit
        other = await h.sms_login(phone)
        first = await h.sms_login(phone)
        r2 = (await h.http.post("/v1/auth/refresh", json={"refresh_token": first["refresh_token"]})).json()
        r3 = (await h.http.post("/v1/auth/refresh", json={"refresh_token": r2["refresh_token"]})).json()
        replies = await asyncio.gather(
            h.http.post("/v1/auth/refresh", json={"refresh_token": r3["refresh_token"]}),
            h.http.post("/v1/auth/logout", json={"refresh_token": first["refresh_token"]}),
            h.http.post("/v1/auth/refresh", json={"refresh_token": r3["refresh_token"]}),
            h.http.post("/v1/auth/logout", json={"refresh_token": r2["refresh_token"]}),
        )
        assert [r.status_code for r in replies if r.status_code not in (200, 204, 401)] == []
        assert await _live_tokens(h, first["refresh_token"]) == 0
        refreshed = await h.http.post("/v1/auth/refresh", json={"refresh_token": other["refresh_token"]})
        assert refreshed.status_code == 200


async def test_access_tokens_expire_after_15_minutes(h):
    tokens = await h.sms_login()
    assert (await h.http.get("/v1/me", headers=bearer(tokens))).status_code == 200
    h.clock.advance(minutes=15)
    expired = await h.http.get("/v1/me", headers=bearer(tokens))
    assert expired.status_code == 401
    assert expired.json()["error"] == {"code": "token_expired", "message": "登录已过期", "retryable": True}
    fresh = await h.http.post("/v1/auth/refresh", json={"refresh_token": tokens["refresh_token"]})
    assert (await h.http.get("/v1/me", headers=bearer(fresh.json()))).status_code == 200


async def test_missing_or_forged_tokens(h):
    assert (await h.http.get("/v1/me")).json()["error"]["code"] == "unauthorized"
    forged = await h.http.get("/v1/me", headers={"Authorization": "Bearer abc.def.ghi"})
    assert forged.status_code == 401 and forged.json()["error"]["code"] == "invalid_token"
