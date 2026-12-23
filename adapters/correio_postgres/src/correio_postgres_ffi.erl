-module(correio_postgres_ffi).
-export([protect/1]).
%% Driver exceptions and crashes must never expose foreign messages or imply that
%% an external mutation rolled back. A crash gives no answer, as a lost reply does.
%% Normal typed errors pass through unchanged.
protect(Function) ->
  try Function() catch _:_ -> {error, unavailable} end.
