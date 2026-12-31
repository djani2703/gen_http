%%%-------------------------------------------------------------------
%% @doc
%% HTTP connection worker.
%%
%% Accepts a connection from the shared listening socket and starts a
%% replacement worker to continue accepting connections. It parses the
%% accepted connection's HTTP request and dispatches it to the callback.
%% @end
%%%-------------------------------------------------------------------

-module(gen_http_server).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

%% API
-export([start_link/4]).
%% Gen Server callbacks
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

-define(MAX_BODY_SIZE, 1048576).
-define(MAX_HEADERS, 100).

-record(state,
        {body_chunks = [],
         callback,
         content_remaining = 0,
         header_count = 0,
         headers = [],
         listen_socket,
         request_line,
         socket,
         sup_pid,
         user_data}).

-type header_name() :: atom() | binary().
-type state() :: #state{}.

%%====================================================================
%% API
%%====================================================================

%% @doc Starts a connection worker linked to the calling process.
-spec start_link(module(), gen_tcp:socket(), pid(), term()) ->
                    {ok, pid()} | {error, term()}.
start_link(Callback, ListenSocket, SupPid, Args) ->
    gen_server:start_link(?MODULE, {Callback, ListenSocket, SupPid, Args}, []).

%%====================================================================
%% Gen Server callbacks
%%====================================================================

%% @doc Initializes the worker and schedules it to accept a connection.
-spec init({module(), gen_tcp:socket(), pid(), term()}) ->
              {ok, state(), {continue, accept}} | {stop, {callback_init_failed, term()}}.
init({Callback, ListenSocket, SupPid, Args}) ->
    case Callback:init(Args) of
        {ok, UserData} ->
            State =
                #state{callback = Callback,
                       listen_socket = ListenSocket,
                       sup_pid = SupPid,
                       user_data = UserData},
            {ok, State, {continue, accept}};
        {error, Reason} ->
            {stop, {callback_init_failed, Reason}}
    end.

%% @doc Replies to synchronous calls that are not supported by this worker.
-spec handle_call(term(), gen_server:from(), state()) ->
                     {reply, {error, unsupported_call}, state()}.
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_call}, State}.

%% @doc Ignores casts because the worker has no public cast API.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Request, State) ->
    {noreply, State}.

%% @doc Accepts a connection and starts a replacement acceptor.
-spec handle_continue(accept, state()) ->
                         {noreply, state()} |
                         {noreply, state(), {continue, accept}} |
                         {stop, term(), state()}.
handle_continue(accept, #state{listen_socket = ListenSocket, sup_pid = SupPid} = State) ->
    case gen_tcp:accept(ListenSocket) of
        {ok, Socket} ->
            case gen_http_sup:start_child(SupPid) of
                {ok, ChildPid} when is_pid(ChildPid) ->
                    activate_socket(State#state{socket = Socket});
                {ok, ChildPid, _Info} when is_pid(ChildPid) ->
                    activate_socket(State#state{socket = Socket});
                Error ->
                    ?LOG_ERROR("Child not started with: ~p", [Error]),
                    ok = gen_tcp:close(Socket),
                    {noreply, State, {continue, accept}}
            end;
        Error ->
            ?LOG_ERROR("Connection not established with: ~p", [Error]),
            {stop, {accept_failed, Error}, State}
    end.

%% @doc Handles HTTP parser and TCP messages for the accepted connection.
-spec handle_info(term(), state()) ->
                     {noreply, state()} |
                     {noreply, state(), gen_server:action()} |
                     {stop, term(), state()}.
%% HTTP request
handle_info({http, Socket, {http_request, _Method, _Uri, _Version} = Request},
            #state{request_line = undefined, socket = Socket} = State) ->
    activate_socket(State#state{request_line = Request});
%% HTTP headers
handle_info({http, Socket, {http_header, _Index, Name, _RawName, Value}},
            #state{header_count = Count,
                   request_line = Request,
                   socket = Socket} =
                State)
    when Request =/= undefined, Count < ?MAX_HEADERS ->
    case process_header(Name, Value, State) of
        {ok, NewState} ->
            activate_socket(NewState#state{header_count = Count + 1});
        {error, StatusCode} ->
            reject_request(StatusCode, State)
    end;
handle_info({http, Socket, {http_header, _HttpVersion, _Name, _RawName, _Value}},
            #state{socket = Socket} = State) ->
    reject_request(400, State);
%% End of headers: no body
handle_info({http, Socket, http_eoh},
            #state{content_remaining = 0,
                   request_line = Request,
                   socket = Socket} =
                State)
    when Request =/= undefined ->
    complete_request(State);
%% End of headers: body expected
handle_info({http, Socket, http_eoh},
            #state{request_line = Request, socket = Socket} = State)
    when Request =/= undefined ->
    case maybe_send_continue(State) of
        ok ->
            case inet:setopts(Socket, [{packet, raw}]) of
                ok ->
                    activate_socket(State);
                {error, Reason} ->
                    {stop, {setopts_failed, Reason}, State}
            end;
        {error, Reason} ->
            {stop, {send_failed, Reason}, State}
    end;
%% HTTP body
handle_info({tcp, Socket, Data},
            #state{body_chunks = Chunks,
                   content_remaining = Remaining,
                   socket = Socket} =
                State)
    when is_binary(Data), Remaining > 0 ->
    case byte_size(Data) of
        Size when Size < Remaining ->
            NewState =
                State#state{body_chunks = [Data | Chunks], content_remaining = Remaining - Size},
            activate_socket(NewState);
        _Size ->
            <<BodyPart:Remaining/binary, _Rest/binary>> = Data,
            NewState = State#state{body_chunks = [BodyPart | Chunks], content_remaining = 0},
            complete_request(NewState)
    end;
%% HTTP parsing error
handle_info({http, Socket, {http_error, _ParseError}}, #state{socket = Socket} = State) ->
    reject_request(400, State);
%% TCP connection closed
handle_info({tcp_closed, Socket}, #state{socket = Socket} = State) ->
    {stop, normal, State};
%% TCP error
handle_info({tcp_error, Socket, Reason}, #state{socket = Socket} = State) ->
    {stop, {tcp_error, Reason}, State};
%% Unexpected message
handle_info(Message, State) ->
    ?LOG_WARNING("Unexpected message: ~p", [Message]),
    {noreply, State}.

%% @doc Closes the accepted connection when the worker terminates.
-spec terminate(term(), state()) -> ok.
terminate(_Reason, #state{socket = Socket}) ->
    case Socket of
        undefined ->
            ok;
        _Other ->
            ok = gen_tcp:close(Socket)
    end.

%%====================================================================
%% Internal functions
%%====================================================================

%% @doc Enables active-once delivery for the accepted socket.
-spec activate_socket(state()) ->
                         {noreply, state()} | {stop, {setopts_failed, term()}, state()}.
activate_socket(#state{socket = Socket} = State) ->
    case inet:setopts(Socket, [{active, once}]) of
        ok ->
            {noreply, State};
        {error, Reason} ->
            ?LOG_ERROR("Could not activate socket: ~p", [Reason]),
            ok = gen_tcp:close(Socket),
            {stop, {setopts_failed, Reason}, State}
    end.

%% @doc Processes a request header, validates framing, and updates the state.
-spec process_header(header_name(), binary(), state()) ->
                        {ok, state()} | {error, 400 | 413 | 501}.
process_header('Content-Length' = Name, Value, #state{headers = Headers} = State) ->
    case lists:keymember(Name, 1, Headers) of
        true ->
            {error, 400};
        false ->
            case parse_content_length(Value) of
                {ok, Length} ->
                    {ok,
                     State#state{content_remaining = Length, headers = [{Name, Value} | Headers]}};
                {error, StatusCode} ->
                    {error, StatusCode}
            end
    end;
%% Transfer-Encoding is not supported
process_header('Transfer-Encoding', _Value, _State) ->
    {error, 501};
%% Other headers
process_header(Name, Value, #state{headers = Headers} = State) ->
    {ok, State#state{headers = [{Name, Value} | Headers]}}.

%% @doc Parses and bounds a Content-Length value.
-spec parse_content_length(binary()) -> {ok, non_neg_integer()} | {error, 400 | 413}.
parse_content_length(Value) ->
    case re:run(Value, <<"^[0-9]+$">>, [{capture, none}]) of
        match ->
            Length = binary_to_integer(Value),
            case Length =< ?MAX_BODY_SIZE of
                true ->
                    {ok, Length};
                false ->
                    {error, 413}
            end;
        nomatch ->
            {error, 400}
    end.

%% @doc Sends the interim response when the request expects 100 Continue.
-spec maybe_send_continue(state()) -> ok | {error, term()}.
maybe_send_continue(#state{headers = Headers, socket = Socket}) ->
    case lists:any(fun ({Name, Value}) when is_binary(Name) ->
                           string:lowercase(Name) =:= <<"expect">>
                           andalso string:lowercase(Value) =:= <<"100-continue">>;
                       ({'Expect', Value}) ->
                           string:lowercase(Value) =:= <<"100-continue">>;
                       (_OtherHeader) ->
                           false
                   end,
                   Headers)
    of
        true ->
            gen_tcp:send(Socket, <<"HTTP/1.1 100 Continue\r\n\r\n">>);
        false ->
            ok
    end.

%% @doc Completes the HTTP request and initiates server termination.
-spec complete_request(state()) ->
                          {stop, normal, state()} | {stop, {send_failed, term()}, state()}.
complete_request(State) ->
    case handle_http_request(State) of
        ok ->
            {stop, normal, State};
        {error, Reason} ->
            {stop, {send_failed, Reason}, State}
    end.

%% @doc Invokes the callback for a complete request and sends its response.
-spec handle_http_request(state()) -> ok | {error, term()}.
handle_http_request(#state{body_chunks = Chunks,
                           callback = Callback,
                           headers = Headers,
                           request_line = {http_request, Method, _Uri, _Version} = Request,
                           socket = Socket,
                           user_data = UserData}) ->
    Body = iolist_to_binary(lists:reverse(Chunks)),
    Reply = dispatch(Method, Request, lists:reverse(Headers), Body, Callback, UserData),
    gen_tcp:send(Socket, Reply).

%% @doc Sends an HTTP error response and stops the connection worker.
-spec reject_request(400 | 413 | 501, state()) -> {stop, normal, state()}.
reject_request(StatusCode, #state{socket = Socket} = State) ->
    Reason = reason_phrase(StatusCode),
    Reply =
        [<<"HTTP/1.1 ">>,
         integer_to_binary(StatusCode),
         <<" ">>,
         Reason,
         <<"\r\nContent-Length: 0\r\n">>,
         <<"Connection: close\r\n\r\n">>],
    gen_tcp:send(Socket, Reply),
    {stop, normal, State}.

%% @doc Returns the reason phrase for a supported error status.
-spec reason_phrase(400 | 413 | 501) -> binary().
reason_phrase(400) ->
    <<"Bad Request">>;
reason_phrase(413) ->
    <<"Content Too Large">>;
reason_phrase(501) ->
    <<"Not Implemented">>.

%% @doc Dispatches a request to the matching callback method.
-spec dispatch(term(), term(), gen_http:headers(), binary(), module(), term()) ->
                  iodata().
dispatch('GET', Request, Headers, _Body, Callback, UserData) ->
    Callback:get(Request, Headers, UserData);
dispatch('DELETE', Request, Headers, _Body, Callback, UserData) ->
    Callback:delete(Request, Headers, UserData);
dispatch('HEAD', Request, Headers, _Body, Callback, UserData) ->
    Callback:head(Request, Headers, UserData);
dispatch('POST', Request, Headers, Body, Callback, UserData) ->
    Callback:post(Request, Headers, Body, UserData);
dispatch('PUT', Request, Headers, Body, Callback, UserData) ->
    Callback:put(Request, Headers, Body, UserData);
dispatch('TRACE', Request, Headers, Body, Callback, UserData) ->
    Callback:trace(Request, Headers, Body, UserData);
dispatch('OPTIONS', Request, Headers, Body, Callback, UserData) ->
    Callback:options(Request, Headers, Body, UserData);
dispatch(_Method, Request, Headers, Body, Callback, UserData) ->
    Callback:other_methods(Request, Headers, Body, UserData).
