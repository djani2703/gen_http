%%%-------------------------------------------------------------------
%% @doc
%% Generic HTTP Server Supervisor.
%%
%% This supervisor opens a TCP listening socket and manages HTTP server
%% processes that share the socket.
%%
%% Server workers are started dynamically via start_child/1 and are
%% temporary, so they are not restarted if they terminate.
%%
%% The supervisor uses a simple_one_for_one strategy.
%% @end
%%%-------------------------------------------------------------------

-module(gen_http_sup).

-behaviour(supervisor).

%% API
-export([start_link/4, start_child/1]).
%% Supervisor callbacks
-export([init/1]).

-define(LISTEN_OPTIONS, [binary, {active, false}, {packet, http_bin}, {reuseaddr, true}]).

-type ip_address() :: inet:ip_address() | undefined.
-type init_args() :: {module(), ip_address(), inet:port_number(), term()}.

%%====================================================================
%% API
%%====================================================================

%% @doc Starts the HTTP server supervisor and its initial worker.
-spec start_link(module(), ip_address(), inet:port_number(), term()) ->
                    supervisor:startlink_ret().
start_link(Callback, IP, Port, Args) ->
    case supervisor:start_link(?MODULE, {Callback, IP, Port, Args}) of
        {ok, SupPid} ->
            case start_child(SupPid) of
                {ok, ChildPid} when is_pid(ChildPid) ->
                    {ok, SupPid};
                {ok, ChildPid, _Info} when is_pid(ChildPid) ->
                    {ok, SupPid};
                Error ->
                    ok = gen_server:stop(SupPid),
                    {error, {child_start_failed, Error}}
            end;
        Error ->
            Error
    end.

%% @doc Starts a new HTTP server worker under the given supervisor.
-spec start_child(pid()) -> supervisor:startchild_ret().
start_child(SupPid) ->
    supervisor:start_child(SupPid, []).

%%====================================================================
%% Supervisor callbacks
%%====================================================================

-spec init(init_args()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Callback, IP, Port, Args}) ->
    case gen_tcp:listen(Port, get_listen_options(IP)) of
        {ok, ListenSocket} ->
            SupFlags = #{strategy => simple_one_for_one},
            ChildSpec =
                #{id => gen_http_server,
                  start => {gen_http_server, start_link, [Callback, ListenSocket, self(), Args]},
                  restart => temporary,
                  shutdown => 5000,
                  type => worker,
                  modules => [gen_http_server]},
            {ok, {SupFlags, [ChildSpec]}};
        {error, Reason} ->
            exit({listen_failed,
                  #{ip => IP,
                    port => Port,
                    reason => Reason}})
    end.

%%====================================================================
%% Internal functions
%%====================================================================

-spec get_listen_options(ip_address()) -> [gen_tcp:listen_option()].
get_listen_options(undefined) ->
    ?LISTEN_OPTIONS;
get_listen_options(IP) ->
    [{ip, IP} | ?LISTEN_OPTIONS].
