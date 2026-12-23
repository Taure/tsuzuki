-module(tsuzuki_test_repo).
-moduledoc false.

-behaviour(kura_repo).

-export([otp_app/0]).

otp_app() -> tsuzuki.
