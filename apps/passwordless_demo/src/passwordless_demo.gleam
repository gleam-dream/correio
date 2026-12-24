//// Local-only application consumer. The caller supplies the challenge store.

import correio/address
import correio/capture
import correio/challenge
import correio/delivery
import correio/message
import correio/passwordless as auth
import correio/passwordless/store
import correio_mailbox
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response, Response}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/time/timestamp
import gleam/uri
import identity.{type AccountId, AccountId}

pub opaque type Demo {
  Demo(
    runtime: Runtime(State),
    issuers_pid: process.Pid,
    issuers: factory.Supervisor(IssueJob, process.Subject(Run)),
    capture: capture.Capture,
    port: Int,
  )
}

pub type Runtime(state)

/// The process that owns the application state, reachable from issue workers.
type Owner

/// One admitted issue request, handed to a supervised worker so that the
/// reply never waits for the account check, issuance, or delivery.
type IssueJob {
  IssueJob(
    owner: Owner,
    service: auth.Service(AccountId),
    send: delivery.Sender,
    origin: String,
    destination: String,
    mode: Mode,
    browser: String,
  )
}

type Run {
  Run
}

pub type StartError {
  CaptureFailed
  IssueWorkersFailed
  ListenerFailed
}

pub type StopError {
  RuntimeStopFailed
  CaptureStopFailed
}

type Account {
  Account(id: AccountId, email: String, enabled: Bool)
}

type Mode {
  Link
  Code
}

type Verification {
  AwaitingAnswer(Option(String))
  /// The store gave no answer to this attempt, so it may have succeeded.
  Unanswered(auth.Attempt)
  Confirmed(challenge.Verified(AccountId))
}

type Pending {
  Pending(
    account: AccountId,
    id: String,
    destination: String,
    browser: String,
    csrf: String,
    mode: Mode,
    verification: Verification,
    expires_at: Int,
  )
}

type Session {
  Session(principal: identity.Principal, expires_at: Int)
}

type Window {
  Window(start: Int, count: Int)
}

type State {
  State(
    service: auth.Service(AccountId),
    issuers: factory.Supervisor(IssueJob, process.Subject(Run)),
    send: delivery.Sender,
    mailbox: Option(correio_mailbox.Mailbox),
    origin: String,
    account: Account,
    pending: Dict(String, Pending),
    sessions: Dict(String, Session),
    publications: Dict(String, String),
    admission: Dict(String, Window),
    fail_publication: Bool,
  )
}

pub fn start(service: auth.Service(AccountId)) -> Result(Demo, StartError) {
  start_configured(service, False, fn(send) { send })
}

/// Wraps the capture-backed sender, for example to fault or observe delivery
/// in tests. The capture still receives whatever the wrapper passes on.
pub fn start_with_sender(
  service: auth.Service(AccountId),
  wrap: fn(delivery.Sender) -> delivery.Sender,
) -> Result(Demo, StartError) {
  start_configured(service, False, wrap)
}

/// Explicit local-development option: expose captured messages at /dev/mailbox.
pub fn start_with_mailbox(
  service: auth.Service(AccountId),
) -> Result(Demo, StartError) {
  start_configured(service, True, fn(send) { send })
}

fn start_configured(
  service: auth.Service(AccountId),
  expose_mailbox: Bool,
  wrap: fn(delivery.Sender) -> delivery.Sender,
) -> Result(Demo, StartError) {
  use mail <- result.try(
    capture.start(100) |> result.map_error(fn(_) { CaptureFailed }),
  )
  let mailbox = case expose_mailbox {
    True -> {
      let assert Ok(mailbox) = correio_mailbox.new(mail, at: "/dev/mailbox")
      Some(mailbox)
    }
    False -> None
  }
  // Workers are temporary: a crashed worker may have sent mail, so it is
  // never restarted and the mail is never sent twice.
  use actor.Started(issuers_pid, issuers) <- result.try(
    factory.worker_child(start_issuer)
    |> factory.restart_strategy(supervision.Temporary)
    |> factory.start
    |> result.map_error(fn(_) {
      let _ = capture.stop(mail)
      IssueWorkersFailed
    }),
  )
  case
    start_runtime(
      fn(port) {
        State(
          service,
          issuers,
          wrap(capture.sender(mail)),
          mailbox,
          "http://127.0.0.1:" <> int.to_string(port),
          Account(AccountId(7), "alice@example.com", True),
          dict.new(),
          dict.new(),
          dict.new(),
          dict.new(),
          False,
        )
      },
      handle,
    )
  {
    Ok(#(runtime, port)) -> Ok(Demo(runtime, issuers_pid, issuers, mail, port))
    Error(_) -> {
      stop_supervisor(issuers_pid)
      let _ = capture.stop(mail)
      Error(ListenerFailed)
    }
  }
}

pub fn port(demo: Demo) -> Int {
  demo.port
}

pub fn origin(demo: Demo) -> String {
  "http://127.0.0.1:" <> int.to_string(demo.port)
}

/// The same explicitly owned capture injected into the application's sender.
pub fn mail_capture(demo: Demo) -> capture.Capture {
  demo.capture
}

/// The number of issue workers still running. Zero means no worker is
/// running; it does not mean every admitted request was handled, because a
/// worker that failed to start, a failed issuance, and an uncertain delivery
/// all leave zero behind.
pub fn issue_workers(demo: Demo) -> Int {
  factory.count_children(demo.issuers)
}

pub fn fail_next_publication(demo: Demo) -> Result(Nil, Nil) {
  runtime_call(demo.runtime, fn(state) {
    #(State(..state, fail_publication: True), Nil)
  })
}

pub fn set_account(
  demo: Demo,
  email: String,
  enabled: Bool,
) -> Result(Nil, Nil) {
  runtime_call(demo.runtime, fn(state) {
    #(State(..state, account: Account(..state.account, email:, enabled:)), Nil)
  })
}

pub fn stop(demo: Demo) -> Result(Nil, StopError) {
  use _ <- result.try(
    stop_runtime(demo.runtime) |> result.map_error(fn(_) { RuntimeStopFailed }),
  )
  stop_supervisor(demo.issuers_pid)
  capture.stop(demo.capture) |> result.map_error(fn(_) { CaptureStopFailed })
}

fn handle(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  let inspects_mail =
    request.path == "/dev/mailbox"
    || string.starts_with(request.path, "/dev/mailbox/")
  case state.mailbox {
    Some(mailbox) if inspects_mail -> #(
      state,
      correio_mailbox.handle(mailbox, request),
    )
    _ -> handle_application(state, request)
  }
}

fn handle_application(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  let now = milliseconds()
  let state = prune(state, now)
  case request.method, request.path {
    http.Get, "/" -> #(
      state,
      response(
        200,
        "<form method=post action=/issue><input name=email><button>Email sign-in link</button></form>",
      ),
    )
    http.Post, "/issue" -> issue(state, request, now)
    http.Get, "/login" -> landing(state, request)
    http.Get, "/confirm" -> confirm_page(state, request)
    http.Get, "/code" -> code_page(state, request)
    http.Post, "/confirm" -> confirm(state, request)
    http.Get, "/session" -> session(state, request, now)
    _, _ -> #(state, response(404, "Not found"))
  }
}

/// The reply depends only on the request and admission, never on whether the
/// account exists: the account check, issuance, and delivery run afterwards in
/// a supervised worker, whose failures are logged rather than answered.
fn issue(
  state: State,
  request: Request(String),
  now: Int,
) -> #(State, Response(String)) {
  case header(request, "origin") == state.origin {
    False -> #(state, response(403, "Request refused"))
    True -> {
      let fields = parameters(request.body)
      let destination = field(fields, "email")
      let mode = case field(fields, "mode") {
        "code" -> Code
        _ -> Link
      }
      let browser = challenge.random_token()
      let #(state, origin_allowed) =
        admit(state, "origin:" <> state.origin, 20, now)
      let #(state, destination_allowed) =
        admit(state, "destination:" <> destination, 3, now)
      case
        origin_allowed
        && destination_allowed
        && bit_array.byte_size(bit_array.from_string(destination)) <= 320
      {
        False -> Nil
        True -> {
          let job =
            IssueJob(
              owner(),
              state.service,
              state.send,
              state.origin,
              destination,
              mode,
              browser,
            )
          case factory.start_child(state.issuers, job) {
            Ok(worker) -> process.send(worker.data, Run)
            Error(_) -> log_warning("demo: the issue worker did not start")
          }
        }
      }
      #(
        state,
        Response(
          202,
          [#("set-cookie", cookie("browser", browser)), ..security_headers()],
          "If this account exists, an email is ready.",
        ),
      )
    }
  }
}

fn start_issuer(job: IssueJob) -> actor.StartResult(process.Subject(Run)) {
  actor.new(job)
  |> actor.on_message(fn(job, _run) {
    run_issue(job)
    actor.stop()
  })
  |> actor.start
}

fn run_issue(job: IssueJob) -> Nil {
  case owner_call(job.owner, fn(state) { #(state, claim(state, job)) }) {
    Ok(Some(account)) -> issue_and_send(job, account)
    Ok(None) -> Nil
    Error(Nil) -> log_warning("demo: the application stopped before issuance")
  }
}

/// The account that may receive a challenge for this destination, if any.
fn claim(state: State, job: IssueJob) -> Option(AccountId) {
  case state.account.enabled && state.account.email == job.destination {
    True -> Some(state.account.id)
    False -> None
  }
}

fn issue_and_send(job: IssueJob, account: AccountId) -> Nil {
  let method = case job.mode {
    Link -> auth.MagicLink
    Code -> auth.EmailCode(challenge.SixDigits)
  }
  // An address the mail cannot carry ends here, before any challenge or
  // pending flow exists.
  case address.parse(job.destination) {
    Error(_) -> log_warning("demo: the account's address cannot receive mail")
    Ok(to) ->
      case auth.issue(job.service, account, job.destination, method) {
        Error(_) -> log_warning("demo: challenge issuance failed")
        Ok(issued) ->
          case sign_in_mail(job, to, issued) {
            Error(_) -> log_warning("demo: the sign-in mail could not be built")
            Ok(mail) -> record_and_send(job, account, issued, mail)
          }
      }
  }
}

fn record_and_send(
  job: IssueJob,
  account: AccountId,
  issued: auth.Issued,
  mail: message.Message,
) -> Nil {
  let pending =
    Pending(
      account,
      issued.id,
      job.destination,
      job.browser,
      challenge.random_token(),
      job.mode,
      AwaitingAnswer(None),
      issued.expires_at,
    )
  // The pending state exists before the mail does, so a link opened as soon
  // as it arrives finds it.
  case owner_call(job.owner, fn(state) { record(state, pending) }) {
    Ok(True) -> send(job, mail)
    _ -> log_warning("demo: pending sign-ins are full; no mail was sent")
  }
}

fn record(state: State, pending: Pending) -> #(State, Bool) {
  case dict.size(state.pending) < most_pending {
    True -> #(
      State(
        ..state,
        pending: dict.insert(state.pending, pending.browser, pending),
      ),
      True,
    )
    False -> #(state, False)
  }
}

fn sign_in_mail(
  job: IssueJob,
  to: address.Address,
  issued: auth.Issued,
) -> Result(message.Message, Nil) {
  let id = issued.id
  let body = case job.mode {
    Link -> job.origin <> "/login?id=" <> id <> "&answer=" <> issued.answer
    Code ->
      "Challenge: "
      <> id
      <> "\nCode: "
      <> issued.answer
      <> "\n"
      <> job.origin
      <> "/code?id="
      <> id
  }
  let assert Ok(from) = address.parse("login@example.com")
  // The mail takes its identity and time from the challenge, so a resend of
  // this challenge is the same message and a bounce maps to it.
  use mail_id <- result.try(message.id(id) |> result.replace_error(Nil))
  message.new(
    from,
    to,
    "Sign in",
    message.Text(body),
    id: mail_id,
    at: timestamp.from_unix_seconds_and_nanoseconds(
      0,
      issued.issued_at * 1_000_000,
    ),
  )
  |> result.replace_error(Nil)
}

/// Each outcome is handled on its own and nothing is resent. An unknown
/// outcome may have delivered the link, so its pending flow stays.
fn send(job: IssueJob, mail: message.Message) -> Nil {
  case job.send(mail) {
    delivery.Accepted(_) -> Nil
    delivery.OutcomeUnknown ->
      log_warning("demo: sign-in mail delivery is uncertain; it is not resent")
    delivery.NotSent(_) -> {
      forget(job)
      log_warning("demo: sign-in mail was not sent")
    }
    delivery.Rejected(_) -> {
      forget(job)
      log_warning("demo: sign-in mail was rejected")
    }
  }
}

fn forget(job: IssueJob) -> Nil {
  let _ =
    owner_call(job.owner, fn(state) {
      #(State(..state, pending: dict.delete(state.pending, job.browser)), Nil)
    })
  Nil
}

fn landing(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  let browser = cookie_value(request, "browser")
  let fields = query(request)
  case dict.get(state.pending, browser) {
    Ok(pending) if pending.mode == Link ->
      case
        pending.id == field(fields, "id")
        && bit_array.byte_size(bit_array.from_string(field(fields, "answer")))
        <= 128
      {
        True -> {
          let pending =
            Pending(..pending, verification: case pending.verification {
              AwaitingAnswer(_) -> AwaitingAnswer(Some(field(fields, "answer")))
              phase -> phase
            })
          #(
            State(
              ..state,
              pending: dict.insert(state.pending, browser, pending),
            ),
            Response(
              303,
              [#("location", "/confirm"), ..secret_headers()],
              "Continue to confirmation",
            ),
          )
        }
        False -> #(state, response(403, "Request refused"))
      }
    _ -> #(state, response(403, "Request refused"))
  }
}

fn confirm_page(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  case dict.get(state.pending, cookie_value(request, "browser")) {
    Ok(pending) -> #(
      state,
      response(
        200,
        "<form method=post action=/confirm><input type=hidden name=csrf value="
          <> pending.csrf
          <> "><button>Sign in</button></form>",
      ),
    )
    Error(_) -> #(state, response(403, "Request refused"))
  }
}

/// Each visit starts a new pending state. A reload therefore drops an attempt
/// without an answer, and a code that it consumed is refused.
fn code_page(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  let id = query(request) |> field("id")
  let found =
    state.pending
    |> dict.values
    |> list.find(fn(pending) { pending.id == id && pending.mode == Code })
  case found, dict.size(state.pending) < most_pending {
    Ok(pending), True -> {
      let browser = challenge.random_token()
      let pending =
        Pending(
          ..pending,
          browser:,
          csrf: challenge.random_token(),
          verification: AwaitingAnswer(None),
        )
      let state =
        State(..state, pending: dict.insert(state.pending, browser, pending))
      #(
        state,
        Response(
          200,
          [#("set-cookie", cookie("browser", browser)), ..security_headers()],
          "<form method=post action=/confirm><input type=hidden name=csrf value="
            <> pending.csrf
            <> "><input name=answer><button>Sign in with code</button></form>",
        ),
      )
    }
    _, _ -> #(state, response(403, "Request refused"))
  }
}

fn confirm(
  state: State,
  request: Request(String),
) -> #(State, Response(String)) {
  let browser = cookie_value(request, "browser")
  let fields = parameters(request.body)
  case dict.get(state.pending, browser) {
    Ok(pending) ->
      case
        header(request, "origin") == state.origin
        && field(fields, "csrf") == pending.csrf
        && pending.account == state.account.id
        && state.account.enabled
        && pending.destination == state.account.email
      {
        False -> #(state, response(403, "Request refused"))
        True ->
          case pending.verification {
            Confirmed(evidence) -> publish(state, pending, evidence, request)
            Unanswered(earlier) ->
              verification_result(
                state,
                pending,
                request,
                case auth.verify(state.service, earlier), pending.mode {
                  // The earlier code was wrong, so the one typed now is judged.
                  Error(auth.Refused(store.WrongAnswer)), Code ->
                    submit(state, pending, field(fields, "answer"))
                  settled, _ -> settled
                },
              )
            AwaitingAnswer(link_answer) -> {
              let answer = case pending.mode {
                Code -> field(fields, "answer")
                Link -> option.unwrap(link_answer, "")
              }
              verification_result(
                state,
                pending,
                request,
                submit(state, pending, answer),
              )
            }
          }
      }
    Error(_) -> #(state, response(403, "Request refused"))
  }
}

/// One attempt for each submitted form.
fn submit(
  state: State,
  pending: Pending,
  answer: String,
) -> Result(challenge.Verified(AccountId), auth.VerifyError) {
  auth.verify(
    state.service,
    auth.attempt(state.service, pending.id, state.account.email, answer),
  )
}

fn verification_result(
  state: State,
  pending: Pending,
  request: Request(String),
  outcome: Result(challenge.Verified(AccountId), auth.VerifyError),
) -> #(State, Response(String)) {
  case outcome {
    Ok(evidence) -> publish(state, pending, evidence, request)
    Error(auth.Refused(_)) -> {
      let pending = Pending(..pending, verification: AwaitingAnswer(None))
      #(
        State(
          ..state,
          pending: dict.insert(state.pending, pending.browser, pending),
        ),
        response(403, "Challenge refused"),
      )
    }
    Error(auth.VerifyUnanswered(attempt, _)) -> {
      let pending = Pending(..pending, verification: Unanswered(attempt))
      #(
        State(
          ..state,
          pending: dict.insert(state.pending, pending.browser, pending),
        ),
        response(503, "Verification pending; retry confirmation"),
      )
    }
  }
}

fn publish(
  state: State,
  pending: Pending,
  evidence: challenge.Verified(AccountId),
  request: Request(String),
) -> #(State, Response(String)) {
  let pending = Pending(..pending, verification: Confirmed(evidence))
  let state =
    State(
      ..state,
      pending: dict.insert(state.pending, pending.browser, pending),
    )
  case state.fail_publication {
    True -> #(
      State(..state, fail_publication: False),
      response(503, "Session publication pending; retry confirmation"),
    )
    False -> {
      let publication = challenge.verification_id(evidence)
      let session_id =
        dict.get(state.publications, publication)
        |> result.unwrap(challenge.random_token())
      let sessions =
        state.sessions
        |> dict.delete(cookie_value(request, "session"))
        |> dict.insert(
          session_id,
          Session(
            identity.from_email(evidence),
            challenge.authenticated_at(evidence) + 600_000,
          ),
        )
      let state =
        State(
          ..state,
          sessions:,
          publications: dict.insert(state.publications, publication, session_id),
        )
      #(
        state,
        Response(
          200,
          [#("set-cookie", cookie("session", session_id)), ..security_headers()],
          "Signed in",
        ),
      )
    }
  }
}

fn session(
  state: State,
  request: Request(String),
  now: Int,
) -> #(State, Response(String)) {
  case dict.get(state.sessions, cookie_value(request, "session")) {
    Ok(session) if session.expires_at > now -> #(
      state,
      response(200, "Authenticated native account"),
    )
    _ -> #(state, response(401, "No session"))
  }
}

fn admit(state: State, key: String, limit: Int, now: Int) -> #(State, Bool) {
  case dict.get(state.admission, key) {
    Ok(window) if window.start + 60_000 > now -> #(
      State(
        ..state,
        admission: dict.insert(
          state.admission,
          key,
          Window(..window, count: window.count + 1),
        ),
      ),
      window.count < limit,
    )
    _ ->
      case dict.size(state.admission) < 1000 {
        True -> #(
          State(
            ..state,
            admission: dict.insert(state.admission, key, Window(now, 1)),
          ),
          True,
        )
        False -> #(state, False)
      }
  }
}

/// Sign-ins that may wait for confirmation at one time.
const most_pending = 100

fn prune(state: State, now: Int) -> State {
  let sessions =
    dict.filter(state.sessions, fn(_, value) { value.expires_at > now })
  State(
    ..state,
    pending: dict.filter(state.pending, fn(_, value) {
      value.expires_at + 60_000 > now
    }),
    sessions:,
    publications: dict.filter(state.publications, fn(_, session) {
      dict.has_key(sessions, session)
    }),
    admission: dict.filter(state.admission, fn(_, window) {
      window.start + 60_000 > now
    }),
  )
}

fn response(status: Int, body: String) -> Response(String) {
  Response(status, security_headers(), body)
}

fn security_headers() -> List(#(String, String)) {
  [
    #("cache-control", "no-store"),
    #("referrer-policy", "same-origin"),
    #(
      "content-security-policy",
      "default-src 'none'; form-action 'self'; frame-ancestors 'none'",
    ),
    #("content-type", "text/html; charset=utf-8"),
  ]
}

fn cookie(name: String, value: String) -> String {
  let policy = case name {
    "browser" -> "Lax"
    _ -> "Strict"
  }
  name <> "=" <> value <> "; Path=/; HttpOnly; SameSite=" <> policy
}

fn header(request: Request(String), name: String) -> String {
  request.get_header(request, name) |> result.unwrap("")
}

fn cookie_value(request: Request(String), name: String) -> String {
  request.get_cookies(request) |> field(name)
}

fn query(request: Request(String)) -> List(#(String, String)) {
  request.get_query(request) |> result.unwrap([])
}

fn parameters(value: String) -> List(#(String, String)) {
  uri.parse_query(value) |> result.unwrap([])
}

fn field(fields: List(#(String, String)), name: String) -> String {
  list.key_find(fields, name) |> result.unwrap("")
}

@external(erlang, "correio_demo_ffi", "milliseconds")
fn milliseconds() -> Int

@external(erlang, "correio_demo_ffi", "owner")
fn owner() -> Owner

@external(erlang, "correio_demo_ffi", "owner_call")
fn owner_call(
  owner: Owner,
  function: fn(State) -> #(State, a),
) -> Result(a, Nil)

@external(erlang, "correio_demo_ffi", "stop_supervisor")
fn stop_supervisor(pid: process.Pid) -> Nil

@external(erlang, "correio_demo_ffi", "log_warning")
fn log_warning(text: String) -> Nil

@external(erlang, "correio_demo_ffi", "start")
fn start_runtime(
  initial: fn(Int) -> state,
  handler: fn(state, Request(String)) -> #(state, Response(String)),
) -> Result(#(Runtime(state), Int), Nil)

@external(erlang, "correio_demo_ffi", "call")
fn runtime_call(
  runtime: Runtime(state),
  function: fn(state) -> #(state, a),
) -> Result(a, Nil)

@external(erlang, "correio_demo_ffi", "stop")
fn stop_runtime(runtime: Runtime(state)) -> Result(Nil, Nil)

fn secret_headers() -> List(#(String, String)) {
  security_headers() |> list.key_set("referrer-policy", "no-referrer")
}
