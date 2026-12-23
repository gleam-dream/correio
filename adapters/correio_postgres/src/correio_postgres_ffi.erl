-module(correio_postgres_ffi).
-export([protect/2]).
%% Driver exceptions and crashes must never expose foreign messages or imply that
%% an external mutation rolled back, so the caller names the fault a crash means.
%% Normal typed errors pass through unchanged.
protect(Fault, Function) ->
  try Function() catch _:_ -> {error, Fault} end.
