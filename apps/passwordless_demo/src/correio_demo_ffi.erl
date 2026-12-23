-module(correio_demo_ffi).
-behaviour(gen_server).
-export([start/2, call/2, stop/1, milliseconds/0]).
-export([owner/0, owner_call/2, stop_supervisor/1, log_warning/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
milliseconds() -> erlang:system_time(millisecond).
owner() -> self().
owner_call(Owner, Function) ->
  try gen_server:call(Owner, {admin, Function}, 5000) of Value -> {ok, Value}
  catch _:_ -> {error, nil} end.
stop_supervisor(Pid) -> unlink(Pid), try gen_server:stop(Pid, normal, 5000) catch _:_ -> ok end, nil.
log_warning(Text) -> logger:warning("~ts", [Text]), nil.
start(Initial, Handler) ->
  case gen_tcp:listen(0, [binary, {active, false}, {packet, http_bin}, {packet_size, 8192}, {reuseaddr, true}, {ip, {127,0,0,1}}, {backlog, 32}]) of
    {error, _} -> {error, nil};
    {ok, Listen} ->
      {ok, {_, Port}} = inet:sockname(Listen),
      {ok, State} = gen_server:start(?MODULE, {self(), Initial(Port), Handler}, []),
      Listener = spawn(fun() -> accept(Listen, State) end),
      ok = gen_tcp:controlling_process(Listen, Listener),
      spawn(fun() -> watch_lifetime(State, Listener, Listen) end),
      {ok, {{State, Listener, Listen}, Port}}
  end.
call({State, _, _}, Function) -> owner_call(State, Function).
stop({State, Listener, Listen}) ->
  ListenerRef = monitor(process, Listener), StateRef = monitor(process, State),
  gen_tcp:close(Listen),
  receive {'DOWN', ListenerRef, process, Listener, _} -> ok
  after 100 -> exit(Listener, kill), receive {'DOWN', ListenerRef, process, Listener, _} -> ok end end,
  try gen_server:stop(State, normal, 5000) catch _:_ -> ok end,
  receive {'DOWN', StateRef, process, State, _} -> {ok, nil}
  after 5000 -> {error, nil} end.

watch_lifetime(State, Listener, Listen) ->
  StateRef = monitor(process, State), ListenerRef = monitor(process, Listener),
  receive
    {'DOWN', StateRef, process, State, _} -> gen_tcp:close(Listen), exit(Listener, shutdown);
    {'DOWN', ListenerRef, process, Listener, _} -> try gen_server:stop(State, normal, 5000) catch _:_ -> ok end
  end.
init({Owner, State, Handler}) -> {ok, {monitor(process, Owner), State, Handler}}.
handle_call({admin, Function}, _From, {Owner, State, Handler}) ->
  {Next, Reply} = Function(State), {reply, Reply, {Owner, Next, Handler}};
handle_call({request, Request}, _From, {Owner, State, Handler}) ->
  try Handler(State, Request) of {Next, Reply} -> {reply, Reply, {Owner, Next, Handler}}
  catch _:_ -> {reply, {response, 500, [], <<"Internal error">>}, {Owner, State, Handler}} end.
handle_cast(_, State) -> {noreply, State}.
handle_info({'DOWN', Ref, process, _, _}, {Ref, _, _} = State) -> {stop, normal, State};
handle_info(_, State) -> {noreply, State}.
accept(Listen, State) ->
  case gen_tcp:accept(Listen) of
    {ok, Socket} ->
      %% This process also accepts connections, so whatever a request holds, it
      %% is answered here and never ends the listener.
      Response = try read_request(Socket) of
        {ok, Request} -> try gen_server:call(State, {request, Request}, 15000) catch _:_ -> {response, 503, [], <<"Unavailable">>} end;
        {error, _} -> {response, 400, [], <<"Bad request">>}
      catch _:_ -> {response, 400, [], <<"Bad request">>} end,
      send_response(Socket, Response), gen_tcp:close(Socket), accept(Listen, State);
    {error, closed} -> ok;
    {error, _} -> gen_tcp:close(Listen)
  end.
read_request(Socket) ->
  case gen_tcp:recv(Socket, 0, 5000) of
    {ok, {http_request, Method, {abs_path, Target}, _}} when byte_size(Target) =< 2048 -> headers(Socket, text(Method), Target, [], 0, 0);
    _ -> {error, malformed}
  end.
%% Erlang's HTTP parser gives the methods and header names it knows as atoms
%% and every other one as a binary.
text(Value) when is_atom(Value) -> atom_to_binary(Value);
text(Value) when is_binary(Value) -> Value.
headers(Socket, Method, Target, Headers, Count, Bytes) when Count < 32, Bytes < 8192 ->
  case gen_tcp:recv(Socket, 0, 5000) of
    {ok, {http_header, _, Name, _, Value}} ->
      Key = string:lowercase(text(Name)),
      headers(Socket, Method, Target, [{Key, Value} | Headers], Count+1, Bytes+byte_size(Key)+byte_size(Value));
    {ok, http_eoh} -> body(Socket, Method, Target, Headers);
    _ -> {error, malformed}
  end;
headers(_, _, _, _, _, _) -> {error, size}.
body(Socket, Method, Target, Headers) ->
  false = lists:keymember(<<"transfer-encoding">>, 1, Headers),
  Length = case lists:keyfind(<<"content-length">>, 1, Headers) of false -> 0; {_, Value} -> binary_to_integer(Value) end,
  true = Length >= 0 andalso Length =< 4096,
  ok = inet:setopts(Socket, [{packet, raw}]),
  case Length of 0 -> {ok, request(Method, Target, Headers, <<>>)};
    _ -> case gen_tcp:recv(Socket, Length, 5000) of {ok, Body} -> {ok, request(Method, Target, Headers, Body)}; _ -> {error, body} end
  end.
%% A gleam/http Request.
request(Method, Target, Headers, Body) ->
  {ok, Parsed} = 'gleam@http':parse_method(Method),
  {Path, Query} = case binary:split(Target, <<"?">>) of [P, Q] -> {P, {some, Q}}; [P] -> {P, none} end,
  {request, Parsed, Headers, Body, http, <<"127.0.0.1">>, none, Path, Query}.
send_response(Socket, {response, Status, Headers, Body}) ->
  gen_tcp:send(Socket, ["HTTP/1.1 ", integer_to_list(Status), " Response\r\nConnection: close\r\nContent-Length: ", integer_to_list(byte_size(Body)), "\r\n", [[Name, ": ", Value, "\r\n"] || {Name,Value} <- Headers], "\r\n", Body]).
