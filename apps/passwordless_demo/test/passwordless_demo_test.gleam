import correio/address
import correio/capture
import correio/challenge
import correio/delivery
import correio/message
import correio/passwordless as auth
import correio/passwordless/memory
import correio/passwordless/store
import correio/testing
import correio_mailbox
import correio_postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http/request as http_request
import gleam/http/response.{type Response}
import gleam/int
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/timestamp
import gleeunit
import gleeunit/should
import identity.{AccountId}
import passwordless_demo as demo
import pog

const key = <<"0123456789abcdef0123456789abcdef":utf8>>

type Fixture {
  Fixture(
    demo: demo.Demo,
    pool: process.Pid,
    db: pog.Connection,
    service: auth.Service(identity.AccountId),
  )
}

pub fn main() {
  gleeunit.main()
}

fn start() -> Fixture {
  start_with_store(fn(store) { store })
}

fn start_with_store(
  decorate: fn(store.Store(identity.AccountId)) ->
    store.Store(identity.AccountId),
) -> Fixture {
  start_launched(decorate, demo.start)
}

fn start_with_mailbox() -> Fixture {
  start_launched(fn(store) { store }, demo.start_with_mailbox)
}

/// A store that commits the first verification and loses its acknowledgement.
fn start_losing_first_verify() -> Fixture {
  let count = new_counter()
  start_with_store(fn(backing) {
    store.Store(..backing, verify: fn(command) {
      let reply = backing.verify(command)
      case increment(count) == 1 {
        True -> Error(store.Unavailable)
        False -> reply
      }
    })
  })
}

fn start_with_sender(wrap: fn(delivery.Sender) -> delivery.Sender) -> Fixture {
  start_launched(fn(store) { store }, fn(service) {
    demo.start_with_sender(service, wrap)
  })
}

fn start_launched(
  decorate: fn(store.Store(identity.AccountId)) ->
    store.Store(identity.AccountId),
  launch: fn(auth.Service(identity.AccountId)) ->
    Result(demo.Demo, demo.StartError),
) -> Fixture {
  let name = process.new_name("correio_browser_demo")
  let assert Ok(config) = pog.url_config(name, database_url())
  let assert Ok(pool) = config |> pog.pool_size(4) |> pog.start
  let assert Ok(_) = correio_postgres.migrate(pool.data)
  let codec =
    correio_postgres.Codec(
      fn(account) {
        let AccountId(id) = account
        int.to_string(id)
      },
      fn(raw) { int.parse(raw) |> result.map(AccountId) },
    )
  let assert Ok(rules) = challenge.new("browser-demo", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 120_000, 3, 3_600_000)
  let service = auth.new(decorate(correio_postgres.new(name, codec)), rules)
  let assert Ok(app) = launch(service)
  Fixture(app, pool.pid, pool.data, service)
}

fn stop(fixture: Fixture) {
  demo.stop(fixture.demo) |> should.equal(Ok(Nil))
  stop_pool(fixture.pool)
}

fn header(response: Response(String), name: String) -> String {
  list.key_find(response.headers, name) |> result.unwrap("")
}

fn set_cookie(response: Response(String)) -> String {
  header(response, "set-cookie")
  |> string.split(";")
  |> list.first
  |> result.unwrap("")
}

fn post(
  app: demo.Demo,
  target: String,
  cookie: String,
  body: String,
) -> Response(String) {
  request(
    demo.port(app),
    "POST",
    target,
    [#("origin", demo.origin(app)), #("cookie", cookie)],
    body,
  )
}

fn get(app: demo.Demo, target: String, cookie: String) -> Response(String) {
  request(demo.port(app), "GET", target, [#("cookie", cookie)], "")
}

/// Waits until every admitted issue request's worker has finished, so a test
/// can check what did not happen.
fn await_issue_workers(app: demo.Demo) -> Nil {
  await_issue_workers_until(app, now_ms() + 5000)
}

fn await_issue_workers_until(app: demo.Demo, deadline: Int) -> Nil {
  case demo.issue_workers(app) {
    0 -> Nil
    _ -> {
      { now_ms() < deadline } |> should.be_true
      process.sleep(10)
      await_issue_workers_until(app, deadline)
    }
  }
}

/// Issuance and delivery run after the reply, so a test waits for the mail.
fn await_mails(app: demo.Demo, count: Int) -> List(message.Message) {
  await_mails_until(app, count, now_ms() + 5000)
}

fn await_mails_until(
  app: demo.Demo,
  count: Int,
  deadline: Int,
) -> List(message.Message) {
  let assert Ok(messages) = capture.messages(demo.mail_capture(app))
  case list.length(messages) >= count || now_ms() > deadline {
    True -> messages
    False -> {
      process.sleep(10)
      await_mails_until(app, count, deadline)
    }
  }
}

fn last_mail(app: demo.Demo) -> String {
  let assert Ok(mail) = await_mails(app, 1) |> list.reverse |> list.first
  case message.view(mail).body {
    message.Text(body) | message.Alternative(body, _) -> body
    message.Html(body) -> body
  }
}

fn csrf(page: Response(String)) -> String {
  let assert [_, after] = string.split(page.body, "name=csrf value=")
  let assert [value, ..] = string.split(after, ">")
  value
}

fn link(app: demo.Demo) -> #(String, String) {
  let assert Ok(before) = capture.messages(demo.mail_capture(app))
  let issued = post(app, "/issue", "", "email=alice@example.com")
  await_mails(app, list.length(before) + 1)
  issued.status |> should.equal(202)
  header(issued, "set-cookie")
  |> string.contains("HttpOnly; SameSite=Lax")
  |> should.be_true
  let browser = set_cookie(issued)
  let target = last_mail(app) |> string.replace(demo.origin(app), "")
  #(browser, target)
}

/// The stored status of a challenge, read without the service.
fn statuses(fixture: Fixture, id: String) -> List(String) {
  let assert Ok(rows) =
    pog.query("select status from ecarta_challenges where id=$1")
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(fixture.db)
  rows.rows
}

/// Requests an emailed code and returns the requesting browser's cookie, the
/// challenge, the code, and the page target.
fn code(app: demo.Demo) -> #(String, String, String, String) {
  let assert Ok(before) = capture.messages(demo.mail_capture(app))
  let issued = post(app, "/issue", "", "email=alice@example.com&mode=code")
  await_mails(app, list.length(before) + 1)
  issued.status |> should.equal(202)
  let assert [id_line, code_line, url] = string.split(last_mail(app), "\n")
  #(
    set_cookie(issued),
    string.replace(id_line, "Challenge: ", ""),
    string.replace(code_line, "Code: ", ""),
    string.replace(url, demo.origin(app), ""),
  )
}

fn answer(target: String) -> String {
  let assert [_, answer] = string.split(target, "&answer=")
  answer
}

fn pending_id(target: String) -> String {
  let assert [_, rest] = string.split(target, "id=")
  let assert [id, ..] = string.split(rest, "&")
  id
}

pub fn http_link_get_never_consumes_and_post_rotates_session_test() {
  let fixture = start()
  let app = fixture.demo
  let #(browser, target) = link(app)
  // The sign-in mail is named after its challenge, so a bounce maps to it.
  let assert Ok(mail) = await_mails(app, 1) |> list.reverse |> list.first
  message.message_id(mail)
  |> should.equal("<" <> pending_id(target) <> "@example.com>")
  // Host is attacker.invalid on every actual wire request; links use configured origin.
  last_mail(app) |> string.starts_with(demo.origin(app)) |> should.be_true
  get(app, target, "").status |> should.equal(403)
  let landing = get(app, target, browser)
  landing.status |> should.equal(303)
  header(landing, "location") |> should.equal("/confirm")
  header(landing, "referrer-policy") |> should.equal("no-referrer")
  statuses(fixture, pending_id(target)) |> should.equal(["active"])
  let page = get(app, "/confirm", browser)
  page.body |> string.contains("answer=") |> should.be_false
  let token = csrf(page)
  request(
    demo.port(app),
    "POST",
    "/confirm",
    [#("origin", "https://attacker.invalid"), #("cookie", browser)],
    "csrf=" <> token,
  ).status
  |> should.equal(403)
  post(app, "/confirm", browser, "csrf=wrong").status |> should.equal(403)
  let signed_in =
    post(
      app,
      "/confirm",
      browser <> "; session=fixed-attacker-value",
      "csrf=" <> token,
    )
  signed_in.status |> should.equal(200)
  let session = set_cookie(signed_in)
  session |> should.not_equal("session=fixed-attacker-value")
  header(signed_in, "set-cookie")
  |> string.contains("HttpOnly; SameSite=Strict")
  |> should.be_true
  get(app, "/session", session).status |> should.equal(200)
  get(app, "/session", "session=fixed-attacker-value").status
  |> should.equal(401)
  auth.verify(
    fixture.service,
    pending_id(target),
    "alice@example.com",
    answer(target),
    challenge.random_token(),
  )
  |> should.equal(Error(auth.Refused(store.Consumed)))
  stop(fixture)
}

pub fn http_unknown_account_and_admission_are_neutral_test() {
  let fixture = start()
  let app = fixture.demo
  let known = post(app, "/issue", "", "email=alice@example.com")
  let unknown = post(app, "/issue", "", "email=nobody@example.com")
  known.status |> should.equal(unknown.status)
  known.body |> should.equal(unknown.body)
  set_cookie(unknown) |> string.starts_with("browser=") |> should.be_true
  list.repeat(Nil, 5)
  |> list.each(fn(_) {
    post(app, "/issue", "", "email=alice@example.com").status
    |> should.equal(202)
  })
  list.length(await_mails(app, 3)) |> should.equal(3)
  // Admission refused the rest before any work started.
  await_issue_workers(app)
  let assert Ok(mails) = capture.messages(demo.mail_capture(app))
  list.length(mails) |> should.equal(3)
  stop(fixture)
}

/// Status, body and cookie alone do not hide account existence: a known
/// address whose issuance or delivery is slow would be told apart by its
/// response time. The reply never waits for issuance or delivery, and the
/// challenge is still issued and mailed afterwards.
pub fn http_issue_reply_does_not_wait_for_a_slow_store_test() {
  let slow_ms = 400
  let fixture =
    start_with_store(fn(backing) {
      store.Store(..backing, issue: fn(command) {
        process.sleep(slow_ms)
        backing.issue(command)
      })
    })
  let app = fixture.demo
  let elapsed = fn(email) {
    let started = now_ms()
    post(app, "/issue", "", "email=" <> email).status |> should.equal(202)
    now_ms() - started
  }
  let known = elapsed("alice@example.com")
  let unknown = elapsed("nobody@example.com")
  { known < slow_ms / 2 } |> should.be_true
  { unknown < slow_ms / 2 } |> should.be_true
  let target = last_mail(app)
  let assert Ok(_) =
    auth.verify(
      fixture.service,
      pending_id(target),
      "alice@example.com",
      answer(target),
      challenge.random_token(),
    )
  stop(fixture)
}

/// An account whose stored address cannot be parsed gets no challenge mail
/// and leaves no pending browser flow behind.
pub fn http_unparsable_destination_leaves_no_pending_flow_test() {
  let fixture = start()
  let app = fixture.demo
  demo.set_account(app, "not-an-address", True) |> should.equal(Ok(Nil))
  let issued = post(app, "/issue", "", "email=not-an-address")
  issued.status |> should.equal(202)
  await_issue_workers(app)
  get(app, "/confirm", set_cookie(issued)).status |> should.equal(403)
  let assert Ok([]) = capture.messages(demo.mail_capture(app))
  stop(fixture)
}

/// A delivery whose outcome is unknown may have reached the mailbox: its
/// pending flow stays so the link works, and the mail is never sent again. A
/// definite failure removes the pending flow.
pub fn http_uncertain_delivery_keeps_the_pending_flow_test() {
  let fixture =
    start_with_sender(fn(inner) {
      fn(mail) {
        let _ = inner(mail)
        delivery.OutcomeUnknown
      }
    })
  let app = fixture.demo
  let #(browser, target) = link(app)
  get(app, target, browser).status |> should.equal(303)
  await_issue_workers(app)
  let assert Ok([_]) = capture.messages(demo.mail_capture(app))
  stop(fixture)

  let attempted = process.new_subject()
  let fixture =
    start_with_sender(fn(_inner) {
      fn(_mail) {
        process.send(attempted, Nil)
        delivery.NotSent(delivery.CaptureUnavailable)
      }
    })
  let app = fixture.demo
  let issued = post(fixture.demo, "/issue", "", "email=alice@example.com")
  process.receive(attempted, 5000) |> should.equal(Ok(Nil))
  await_issue_workers(app)
  get(app, "/confirm", set_cookie(issued)).status |> should.equal(403)
  stop(fixture)
}

@external(erlang, "correio_demo_test_ffi", "now_ms")
fn now_ms() -> Int

pub fn http_session_publication_recovers_for_the_same_browser_test() {
  let fixture = start()
  let app = fixture.demo
  let #(browser, target) = link(app)
  get(app, target, browser).status |> should.equal(303)
  let token = csrf(get(app, "/confirm", browser))
  demo.fail_next_publication(app) |> should.equal(Ok(Nil))
  post(app, "/confirm", browser, "csrf=" <> token).status |> should.equal(503)
  post(app, "/confirm", "browser=other", "csrf=" <> token).status
  |> should.equal(403)
  let retry = post(app, "/confirm", browser, "csrf=" <> token)
  retry.status |> should.equal(200)
  let again = post(app, "/confirm", browser, "csrf=" <> token)
  set_cookie(again) |> should.equal(set_cookie(retry))
  get(app, "/session", set_cookie(retry)).status |> should.equal(200)
  stop(fixture)
}

pub fn http_cross_device_code_and_changed_account_policy_test() {
  let fixture = start()
  let app = fixture.demo
  let #(_, id, answer, target) = code(app)
  let page = get(app, target, "")
  page.status |> should.equal(200)
  post(
    app,
    "/confirm",
    set_cookie(page),
    "csrf=" <> csrf(page) <> "&answer=" <> answer,
  ).status
  |> should.equal(200)
  auth.verify(
    fixture.service,
    id,
    "alice@example.com",
    answer,
    challenge.random_token(),
  )
  |> should.equal(Error(auth.Refused(store.Consumed)))
  let #(browser, target) = link(app)
  get(app, target, browser).status |> should.equal(303)
  let token = csrf(get(app, "/confirm", browser))
  demo.set_account(app, "changed@example.com", True) |> should.equal(Ok(Nil))
  post(app, "/confirm", browser, "csrf=" <> token).status |> should.equal(403)
  demo.set_account(app, "alice@example.com", False) |> should.equal(Ok(Nil))
  post(app, "/confirm", browser, "csrf=" <> token).status |> should.equal(403)
  stop(fixture)
}

@external(erlang, "correio_demo_test_ffi", "database_url")
fn database_url() -> String

@external(erlang, "correio_demo_test_ffi", "stop_pool")
fn stop_pool(pid: process.Pid) -> Nil

@external(erlang, "correio_demo_test_ffi", "request")
fn request(
  port: Int,
  method: String,
  target: String,
  headers: List(#(String, String)),
  body: String,
) -> Response(String)

pub fn http_code_identifier_cannot_copy_verified_browser_authority_test() {
  let fixture = start()
  let app = fixture.demo
  let #(_, _, answer, target) = code(app)
  let first = get(app, target, "")
  // Exercise the dangerous state: consumption succeeded but publication failed.
  demo.fail_next_publication(app) |> should.equal(Ok(Nil))
  post(
    app,
    "/confirm",
    set_cookie(first),
    "csrf=" <> csrf(first) <> "&answer=" <> answer,
  ).status
  |> should.equal(503)
  let attacker = get(app, target, "")
  attacker.status |> should.equal(200)
  post(
    app,
    "/confirm",
    set_cookie(attacker),
    "csrf=" <> csrf(attacker) <> "&answer=",
  ).status
  |> should.equal(403)
  get(app, "/session", set_cookie(attacker)).status |> should.equal(401)
  // The retry sends the code again: the cookie alone is no proof.
  enter(app, first, set_cookie(first), "").status |> should.equal(403)
  enter(app, first, set_cookie(first), answer).status |> should.equal(200)
  // Publication does not turn the public challenge identifier into authority.
  let second_attacker = get(app, target, "")
  post(
    app,
    "/confirm",
    set_cookie(second_attacker),
    "csrf=" <> csrf(second_attacker) <> "&answer=wrong",
  ).status
  |> should.equal(403)
  get(app, "/session", set_cookie(second_attacker)).status |> should.equal(401)
  stop(fixture)
}

pub fn http_unanswered_verification_is_asked_again_for_the_same_browser_test() {
  let fixture = start_losing_first_verify()
  let app = fixture.demo
  let #(browser, target) = link(app)
  get(app, target, browser).status |> should.equal(303)
  let token = csrf(get(app, "/confirm", browser))
  post(app, "/confirm", browser, "csrf=" <> token).status |> should.equal(503)
  post(app, "/confirm", "browser=unrelated", "csrf=" <> token).status
  |> should.equal(403)
  // The person opens the link again, and the landing page keeps the state.
  get(app, target, browser).status |> should.equal(303)
  let recovered = post(app, "/confirm", browser, "csrf=" <> token)
  recovered.status |> should.equal(200)
  get(app, "/session", set_cookie(recovered)).status |> should.equal(200)
  stop(fixture)
}

/// The first browser's code consumed the challenge, and its reply was lost.
/// Another browser gets nothing by posting, whatever it types. The first one
/// signs in by typing the code again, also after it opened the page again.
pub fn http_unanswered_code_is_typed_again_only_by_the_same_browser_test() {
  let fixture = start_losing_first_verify()
  let app = fixture.demo
  let #(_, _, answer, target) = code(app)
  let enter = fn(page, typed) { enter(app, page, set_cookie(page), typed) }
  let first = get(app, target, "")
  enter(first, answer).status |> should.equal(503)
  let second = get(app, target, "")
  list.each(["anything", answer], fn(typed) {
    let refused = enter(second, typed)
    refused.status |> should.equal(403)
    header(refused, "set-cookie") |> should.equal("")
  })
  // A wrong code does not lose the right one.
  enter(first, "typo").status |> should.equal(403)
  let reopened = get(app, target, set_cookie(first))
  enter(reopened, answer).status |> should.equal(200)
  enter(first, answer).status |> should.equal(200)
  stop(fixture)
}

/// Posts a typed code from the form of `page`.
fn enter(
  app: demo.Demo,
  page: Response(String),
  cookie: String,
  typed: String,
) -> Response(String) {
  let body = "csrf=" <> csrf(page) <> "&answer=" <> typed
  post(app, "/confirm", cookie, body)
}

/// A browser that signed in has no authority left without the code.
pub fn http_a_signed_in_browser_still_needs_the_code_test() {
  let fixture = start()
  let app = fixture.demo
  let #(_, _, answer, target) = code(app)
  let page = get(app, target, "")
  let browser = set_cookie(page)
  enter(app, page, browser, answer).status |> should.equal(200)
  let reopened = get(app, target, browser)
  let refused = enter(app, reopened, browser, "wrong")
  refused.status |> should.equal(403)
  header(refused, "set-cookie") |> should.equal("")
  stop(fixture)
}

/// An attacker plants their own cookie in another browser, whose person types
/// the right code. The cookie alone gives the attacker no session.
pub fn http_a_planted_cookie_gives_no_session_without_the_code_test() {
  let fixture = start()
  let app = fixture.demo
  let #(planted, _, answer, target) = code(app)
  let page = get(app, target, planted)
  enter(app, page, set_cookie(page), answer).status |> should.equal(200)
  let attacker = get(app, "/confirm", planted)
  list.each(["", "wrong"], fn(typed) {
    let refused = enter(app, attacker, planted, typed)
    refused.status |> should.equal(403)
    header(refused, "set-cookie") |> should.equal("")
  })
  stop(fixture)
}

/// The right code from the same browser returns its evidence until the
/// challenge expires, so the ended session must stay ended.
pub fn http_an_ended_session_is_not_started_again_test() {
  let fixture = start()
  let app = fixture.demo
  let sign_in = fn(session) {
    let #(_, _, answer, target) = code(app)
    let page = get(app, target, "")
    let cookies = set_cookie(page) <> "; " <> session
    let signed_in = enter(app, page, cookies, answer)
    signed_in.status |> should.equal(200)
    #(set_cookie(signed_in), fn() { enter(app, page, cookies, answer) })
  }
  let #(first, again) = sign_in("")
  set_cookie(again()) |> should.equal(first)
  let #(second, _) = sign_in(first)
  get(app, "/session", first).status |> should.equal(401)
  let refused = again()
  refused.status |> should.equal(403)
  header(refused, "set-cookie") |> should.equal("")
  get(app, "/session", first).status |> should.equal(401)
  get(app, "/session", second).status |> should.equal(200)
  stop(fixture)
}

pub type Counter

@external(erlang, "correio_demo_test_ffi", "new_counter")
fn new_counter() -> Counter

@external(erlang, "correio_demo_test_ffi", "increment")
fn increment(counter: Counter) -> Int

pub fn an_unknown_http_method_is_answered_and_the_demo_keeps_serving_test() {
  let fixture = start()
  let port = demo.port(fixture.demo)
  request(port, "PATCH", "/", [], "").status |> should.equal(404)
  // Not a token, so gleam/http refuses it while the request is being read.
  request(port, "UN(KNOWN", "/", [], "").status |> should.equal(400)
  get(fixture.demo, "/", "").status |> should.equal(200)
  stop(fixture)
}

pub fn stop_completes_during_partial_http_request_test() {
  let fixture = start()
  let port = demo.port(fixture.demo)
  let socket = partial_request(port)
  demo.stop(fixture.demo) |> should.equal(Ok(Nil))
  socket_closed(socket) |> should.be_true
  port_closed(port) |> should.be_true
  stop_pool(fixture.pool)
}

pub fn owner_exit_closes_http_listener_test() {
  let subject = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let name = process.new_name("owner_exit_challenges")
      let assert Ok(config) = memory.new(name, 1)
      let assert Ok(_) =
        supervisor.new(supervisor.OneForOne)
        |> supervisor.add(memory.supervised(config))
        |> supervisor.start
      let assert Ok(rules) = challenge.new("browser-demo", "login", key)
      let service = auth.new(memory.store(name), rules)
      let assert Ok(app) = demo.start(service)
      process.send(subject, demo.port(app))
      process.receive_forever(process.new_subject())
    })
  let assert Ok(port) = process.receive(subject, 1000)
  process.kill(owner)
  await_closed_port(port, 100) |> should.be_true
}

fn await_closed_port(port: Int, remaining: Int) -> Bool {
  case port_closed(port), remaining {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(10)
      await_closed_port(port, remaining - 1)
    }
  }
}

pub type Socket

@external(erlang, "correio_demo_test_ffi", "partial_request")
fn partial_request(port: Int) -> Socket

@external(erlang, "correio_demo_test_ffi", "socket_closed")
fn socket_closed(socket: Socket) -> Bool

@external(erlang, "correio_demo_test_ffi", "port_closed")
fn port_closed(port: Int) -> Bool

pub fn run_real_browser() {
  let fixture = start_with_mailbox()
  let app = fixture.demo
  browser_run(
    demo.origin(app),
    fn() {
      let link = last_mail(app)
      let assert Ok(from) = address.parse("mailbox@example.com")
      let assert Ok(to) = address.parse("alice@example.com")
      let html =
        "<h2>Sign in safely</h2><p>Inspect the source and copy the link.</p><script>parent.mailboxPwned=true;fetch('/mailbox-trap')</script><meta http-equiv=refresh content=\"0;url="
        <> link
        <> "\"><img src='/mailbox-trap'><iframe src='"
        <> link
        <> "'></iframe><form action='"
        <> link
        <> "'><input autofocus onfocus=parent.mailboxPwned=true></form><a href='"
        <> link
        <> "'>Sign in</a>"
      let assert Ok(mail) =
        message.new(
          from,
          to,
          "Mailbox safety fixture",
          message.Alternative(link, html),
          id: test_message_id(),
          at: timestamp.system_time(),
        )
      let assert delivery.Accepted(_) =
        capture.send(demo.mail_capture(app), mail)
      link
    },
    fn() { statuses(fixture, pending_id(last_mail(app))) == ["active"] },
  )
  |> should.equal(Ok(Nil))
  stop(fixture)
}

@external(erlang, "correio_demo_test_ffi", "browser_run")
fn browser_run(
  origin: String,
  link: fn() -> String,
  preview: fn() -> Bool,
) -> Result(Nil, Nil)

pub fn http_wrong_code_without_an_answer_does_not_refuse_the_next_code_test() {
  let fixture = start_losing_first_verify()
  let app = fixture.demo
  let #(_, _, answer, target) = code(app)
  let page = get(app, target, "")
  let cookie = set_cookie(page)
  let csrf = "csrf=" <> csrf(page)
  post(app, "/confirm", cookie, csrf <> "&answer=wrong").status
  |> should.equal(503)
  post(app, "/confirm", cookie, csrf <> "&answer=" <> answer).status
  |> should.equal(200)
  stop(fixture)
}

pub fn optional_mailbox_and_flow_helper_use_the_same_capture_test() {
  let normal = start()
  get(normal.demo, "/dev/mailbox", "").status |> should.equal(404)
  stop(normal)
  let fixture = start_with_mailbox()
  let app = fixture.demo
  let assert Ok(reader) = address.parse("alice@EXAMPLE.COM")
  let assert Ok(checkpoint) = capture.checkpoint(demo.mail_capture(app))
  post(app, "/issue", "", "email=alice@example.com").status |> should.equal(202)
  let assert Ok(mail) =
    testing.await(checkpoint, matching: testing.to(reader), timeout_ms: 5000)
  message.view(mail).subject |> string.contains("Sign") |> should.be_true
  let inbox = get(app, "/dev/mailbox", "")
  inbox.status |> should.equal(200)
  inbox.body |> string.contains("/dev/mailbox/1") |> should.be_true
  let detail = get(app, "/dev/mailbox/1", "")
  detail.status |> should.equal(200)
  detail.body |> string.contains("alice@example.com") |> should.be_true
  post(app, "/dev/mailbox/1", "", "").status |> should.equal(405)
  let target = last_mail(app)
  // Inspecting both UI pages did not consume the challenge.
  let assert Ok(_) =
    auth.verify(
      fixture.service,
      pending_id(target),
      "alice@example.com",
      answer(target),
      challenge.random_token(),
    )
  stop(fixture)
}

pub fn custom_mailbox_mount_and_capture_replacement_are_application_owned_test() {
  let assert Ok(outbox) = capture.start(1)
  let assert Ok(ui) = correio_mailbox.new(outbox, at: "/tools/mail")
  let assert Ok(from) = address.parse("sender@example.com")
  let assert Ok(to) = address.parse("reader@example.com")
  let assert Ok(mail) =
    message.new(
      from,
      to,
      "Custom mount",
      message.Text("local mail"),
      id: test_message_id(),
      at: timestamp.system_time(),
    )
  let assert delivery.Accepted(_) = capture.send(outbox, mail)
  let request = http_request.new() |> http_request.set_path("/tools/mail/1")
  correio_mailbox.handle(ui, request).status |> should.equal(200)
  capture.stop(outbox) |> should.equal(Ok(Nil))
  correio_mailbox.handle(ui, request).status |> should.equal(503)
  // The application replaces failed capture and handler together.
  let assert Ok(replacement) = capture.start(1)
  let assert Ok(replacement_ui) =
    correio_mailbox.new(replacement, at: "/tools/mail")
  let assert delivery.Accepted(_) = capture.send(replacement, mail)
  correio_mailbox.handle(replacement_ui, request).status |> should.equal(200)
  capture.stop(replacement) |> should.equal(Ok(Nil))
}

fn test_message_id() -> message.MessageId {
  let assert Ok(id) = message.id("test-message")
  id
}
