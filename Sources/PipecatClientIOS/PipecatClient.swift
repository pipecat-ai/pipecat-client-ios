import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An RTVI client that connects to an RTVI backend and handles bidirectional audio and video communication.
///
/// `PipecatClient` provides a high-level interface for establishing connections, managing media devices,
/// and handling real-time communication with AI bots. It supports both async/await and completion handler patterns
/// for maximum flexibility in different use cases.
@MainActor
open class PipecatClient {

    private let options: PipecatClientOptions
    public private(set) var transport: Transport

    private let messageDispatcher: MessageDispatcher

    private var devicesInitialized: Bool = false
    private var disconnectRequested: Bool = false

    private var functionCallCallbacks: [String: FunctionCallCallback] = [:]

    /// The calls a handler has run for, by tool call ID. A bot that still sends the deprecated
    /// `llm-function-call` reports each call twice, also with `llm-function-call-in-progress`.
    private var handledToolCallIDs: Set<String> = []

    /// The delivery of the words the bot is speaking, or `nil` when it isn't speaking.
    private var botDelivery: [String]?

    /// The RTVI protocol version the bot speaks, as its major, minor and patch numbers; zeros until it's ready.
    private var botVersion: [Int] = [0, 0, 0]

    /// The request that started the bot, whose endpoint, headers and timeout file uploads use.
    private var startBotParams: APIRequest?

    /// The upload route the start-bot response advertised, as `fileUploadUrl`.
    private var advertisedFileUploadURL: String?

    private lazy var onMessage: (RTVIMessageInbound) -> Void = { [weak self] (voiceMessage: RTVIMessageInbound) in
        guard let self else { return }
        guard let type = voiceMessage.type else {
            // Ignoring the message, it doesn't have a type
            return
        }
        Logger.shared.debug("Received voice message \(voiceMessage)")
        switch type {
        case RTVIMessageInbound.MessageType.BOT_READY:
            self.transport.setState(state: .ready)
            if let botReadyData = try? JSONDecoder().decode(BotReadyData.self, from: Data(voiceMessage.data!.utf8)) {
                Logger.shared.info("Bot ready: \(botReadyData)")
                self.botVersion = botReadyData.version.split(separator: ".").map { Int($0) ?? 0 }
                let botMajor = Int(botReadyData.version.split(separator: ".").first ?? "0") ?? 0
                let clientMajor = Int(PipecatClient.rtviProtocolVersion.split(separator: ".").first ?? "0") ?? 0
                if botMajor < clientMajor {
                    Logger.shared.warn(
                        "Bot is running an older RTVI protocol version (\(botReadyData.version)) than the client (\(PipecatClient.rtviProtocolVersion)). Some features may not be available."
                    )
                }
                self.delegate?.onBotReady(botReadyData: botReadyData)
            }
        case RTVIMessageInbound.MessageType.USER_TRANSCRIPTION:
            if let transcript = try? JSONDecoder().decode(Transcript.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onUserTranscript(data: transcript)
            }
        case RTVIMessageInbound.MessageType.BOT_TRANSCRIPTION:
            if let transcript = try? JSONDecoder().decode(BotLLMText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotTranscript(data: transcript)
            }
        case RTVIMessageInbound.MessageType.BOT_LLM_STARTED:
            self.delegate?.onBotLlmStarted()
        case RTVIMessageInbound.MessageType.BOT_LLM_TEXT:
            if let botLLMText = try? JSONDecoder().decode(BotLLMText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotLlmText(data: botLLMText)
            }
        case RTVIMessageInbound.MessageType.BOT_LLM_STOPPED:
            self.delegate?.onBotLlmStopped()
        case RTVIMessageInbound.MessageType.BOT_TTS_STARTED:
            self.delegate?.onBotTtsStarted()
        case RTVIMessageInbound.MessageType.BOT_TTS_TEXT:
            if let botTTSText = try? JSONDecoder().decode(BotTTSText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotTtsText(data: botTTSText)
            }
        case RTVIMessageInbound.MessageType.BOT_TTS_STOPPED:
            self.delegate?.onBotTtsStopped()
        case RTVIMessageInbound.MessageType.SERVER_MESSAGE, RTVIMessageInbound.MessageType.APPEND_TO_CONTEXT_RESULT:
            if let storedData = try? JSONDecoder().decode(Value.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onServerMessage(data: storedData)
            }
        case RTVIMessageInbound.MessageType.METRICS:
            if let metricsData = try? JSONDecoder()
                .decode(PipecatMetrics.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onMetrics(data: metricsData)
            }
        case RTVIMessageInbound.MessageType.USER_STARTED_SPEAKING:
            self.delegate?.onUserStartedSpeaking()
        case RTVIMessageInbound.MessageType.USER_STOPPED_SPEAKING:
            self.delegate?.onUserStoppedSpeaking()
        case RTVIMessageInbound.MessageType.BOT_STARTED_SPEAKING:
            self.delegate?.onBotStartedSpeaking()
        case RTVIMessageInbound.MessageType.BOT_STOPPED_SPEAKING:
            self.delegate?.onBotStoppedSpeaking()
            self.setBotDelivery(nil)
        case RTVIMessageInbound.MessageType.BOT_OUTPUT:
            if let botOutputData = try? JSONDecoder().decode(BotOutputData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotOutput(data: botOutputData)
                if let expression = BotExpressionData(output: botOutputData) {
                    self.delegate?.onBotExpression(data: expression)
                }
                // Only spoken words carry a delivery, as they're spoken.
                if let delivery = botOutputData.delivery {
                    self.setBotDelivery(delivery)
                }
            }
        case RTVIMessageInbound.MessageType.BOT_INTERRUPTED:
            self.delegate?.onBotInterrupted()
        case RTVIMessageInbound.MessageType.USER_MUTE_STARTED:
            self.delegate?.onUserMuteStarted()
        case RTVIMessageInbound.MessageType.USER_MUTE_STOPPED:
            self.delegate?.onUserMuteStopped()
        case RTVIMessageInbound.MessageType.USER_INPUT:
            if let userInput = try? JSONDecoder().decode(UserInputData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onUserInput(data: userInput)
            }
        case RTVIMessageInbound.MessageType.USER_LLM_TEXT:
            if let userLLMText = try? JSONDecoder().decode(UserLLMText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onUserLlmText(data: userLLMText)
            }
        case RTVIMessageInbound.MessageType.VAD_USER_STARTED_SPEAKING:
            self.delegate?.onVadUserStartedSpeaking()
        case RTVIMessageInbound.MessageType.VAD_USER_STOPPED_SPEAKING:
            self.delegate?.onVadUserStoppedSpeaking()
        case RTVIMessageInbound.MessageType.USER_AUDIO_LEVEL:
            if let level = try? JSONDecoder().decode(AudioLevelData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onServerUserAudioLevel(data: level)
            }
        case RTVIMessageInbound.MessageType.BOT_AUDIO_LEVEL:
            if let level = try? JSONDecoder().decode(AudioLevelData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onServerBotAudioLevel(data: level)
            }
        case RTVIMessageInbound.MessageType.SYSTEM_LOG:
            if let systemLog = try? JSONDecoder().decode(SystemLog.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onSystemLog(data: systemLog)
            }
        case RTVIMessageInbound.MessageType.BOT_LLM_MARKER:
            if let marker = try? JSONDecoder().decode(BotLLMMarkerData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotLlmMarker(data: marker)
            }
        case RTVIMessageInbound.MessageType.STT_RAW_TEXT:
            if let rawText = try? JSONDecoder().decode(STTRawTextData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onSttRawText(data: rawText)
            }
        case RTVIMessageInbound.MessageType.LLM_RAW_TEXT:
            if let rawText = try? JSONDecoder().decode(LLMRawText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onLlmRawText(data: rawText)
            }
        case RTVIMessageInbound.MessageType.TTS_RAW_TEXT:
            if let rawText = try? JSONDecoder().decode(TTSRawText.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onTtsRawText(data: rawText)
            }
        case RTVIMessageInbound.MessageType.FLOW_NODE_ENTERED:
            if let node = try? JSONDecoder().decode(FlowNodeEnteredData.self, from: Data(voiceMessage.data!.utf8)) {
                self.flowNode = node
                self.delegate?.onFlowNodeEntered(data: node)
            }
        case RTVIMessageInbound.MessageType.SERVER_RESPONSE:
            _ = self.messageDispatcher.resolve(message: voiceMessage)
        case RTVIMessageInbound.MessageType.ERROR_RESPONSE:
            Logger.shared.warn("RECEIVED ON ERROR_RESPONSE \(voiceMessage)")
            _ = self.messageDispatcher.reject(message: voiceMessage)
            self.delegate?.onMessageError(message: voiceMessage)
        case RTVIMessageInbound.MessageType.ERROR:
            Logger.shared.warn("RECEIVED ON ERROR \(voiceMessage)")
            _ = self.messageDispatcher.reject(message: voiceMessage)
            self.delegate?.onError(message: voiceMessage)
            if let botError = try? JSONDecoder().decode(BotError.self, from: Data(voiceMessage.data!.utf8)) {
                let errorMessage = "Received an error from the Bot: \(botError.error)"
                if botError.fatal {
                    self.disconnect(completion: nil)
                }
            }
        case RTVIMessageInbound.MessageType.LLM_FUNCTION_CALL_STARTED:
            if let startedData = try? JSONDecoder()
                .decode(LLMFunctionCallStartedData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onLLMFunctionCallStarted(data: startedData)
            }
        case RTVIMessageInbound.MessageType.LLM_FUNCTION_CALL_IN_PROGRESS:
            if let inProgressData = try? JSONDecoder()
                .decode(LLMFunctionCallInProgressData.self, from: Data(voiceMessage.data!.utf8)) {
                // A handler can only run when the bot reports which function it calls, and with what arguments.
                if let functionName = inProgressData.functionName {
                    if let arguments = inProgressData.arguments {
                        self.runFunctionCallHandler(
                            functionCallData: LLMFunctionCallData(
                                functionName: functionName,
                                toolCallID: inProgressData.toolCallID,
                                args: arguments
                            )
                        )
                    } else if self.functionCallCallbacks[functionName] != nil {
                        Logger.shared.warn(
                            "[Pipecat Client] Not running the handler for \(functionName): the bot didn't report the call's arguments. Its function call report level for \(functionName) must be ARGUMENTS or FULL."
                        )
                    }
                }
                self.delegate?.onLLMFunctionCallInProgress(data: inProgressData)
            }
        case RTVIMessageInbound.MessageType.LLM_FUNCTION_CALL_STOPPED:
            if let stoppedData = try? JSONDecoder()
                .decode(LLMFunctionCallStoppedData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onLLMFunctionCallStopped(data: stoppedData)
            }
        case RTVIMessageInbound.MessageType.LLM_FUNCTION_CALL:
            if let functionCallData = try? JSONDecoder()
                .decode(LLMFunctionCallData.self, from: Data(voiceMessage.data!.utf8)) {
                self.runFunctionCallHandler(functionCallData: functionCallData)
                Task {
                    await self.delegate?
                        .onLLMFunctionCall(functionCallData: functionCallData) { result in
                            self.sendFunctionCallResult(functionCallData: functionCallData, result: result)
                        }
                }
            }

        case RTVIMessageInbound.MessageType.BOT_LLM_SEARCH_RESPONSE:
            if let searchResponseData = try? JSONDecoder()
                .decode(BotLLMSearchResponseData.self, from: Data(voiceMessage.data!.utf8)) {
                self.delegate?.onBotLlmSearchResponse(data: searchResponseData)
            }
        default:
            Logger.shared.debug("[Pipecat Client] Unrecognized message type: \(type), message: \(voiceMessage)")
        }
    }

    /// Runs the handler registered for the function the bot calls, which answers the bot with its result.
    private func runFunctionCallHandler(functionCallData: LLMFunctionCallData) {
        guard let registeredCallback = self.functionCallCallbacks[functionCallData.functionName],
            self.handledToolCallIDs.insert(functionCallData.toolCallID).inserted
        else {
            return
        }
        Task {
            await registeredCallback(functionCallData) { result in
                self.sendFunctionCallResult(functionCallData: functionCallData, result: result)
            }
        }
    }

    private func sendFunctionCallResult(functionCallData: LLMFunctionCallData, result: Value) {
        let resultData = try? LLMFunctionCallResultData(
            functionName: functionCallData.functionName,
            toolCallID: functionCallData.toolCallID,
            arguments: functionCallData.args,
            result: result
        )
        .convertToRtviValue()
        let resultMessage = RTVIMessageOutbound(
            type: RTVIMessageOutbound.MessageType.LLM_FUNCTION_CALL_RESULT,
            data: resultData
        )
        self.sendMessage(msg: resultMessage) { result in
            if case .failure(let error) = result {
                Logger.shared.error("Failing to send app result message \(error)")
            }
        }
    }

    /// The delegate object that receives PipecatClient events and callbacks.
    ///
    /// Set this property to an object conforming to `PipecatClientDelegate` to receive
    /// notifications about connection state changes, transcription events, bot responses,
    /// and other real-time events during the session.
    ///
    /// - Note: The delegate is held with a weak reference to prevent retain cycles. Its callbacks arrive on
    ///   the main thread.
    private weak var _delegate: PipecatClientDelegate?
    public weak var delegate: PipecatClientDelegate? {
        get {
            return _delegate
        }
        set {
            _delegate = newValue
            self.transportDelegate.target = newValue
        }
    }

    /// Receives the transport's events, which may come from its own threads, for the delegate.
    private let transportDelegate = MainThreadDelegate()

    /// Initializes a new PipecatClient instance with the specified configuration options.
    ///
    /// - Parameter options: Configuration options that specify the transport layer,
    ///   media settings, and other client behaviors.
    public init(options: PipecatClientOptions) {
        Logger.shared.info("Initializing Pipecat Client iOS version \(PipecatClient.libraryVersion)")
        self.options = options
        self.transport = options.transport
        self.messageDispatcher = MessageDispatcher.init(transport: transport)
        // A transport may receive messages on its own threads; they're handled on the main thread.
        self.transport.onMessage = { [weak self] message in
            if Thread.isMainThread {
                self?.onMessage(message)
            } else {
                DispatchQueue.main.async {
                    self?.onMessage(message)
                }
            }
        }
        self.transport.delegate = self.transportDelegate
        self.transport.initialize(options: options)
    }

    /// Initializes local media devices such as camera and microphone (completion-based).
    ///
    /// This method prepares the device's audio and video hardware for use in the session.
    /// Call this method before attempting to connect to ensure proper media device availability.
    ///
    /// - Parameter completion: A closure called when device initialization completes.
    ///   Contains a `Result<Void, AsyncExecutionError>` indicating success or failure.
    ///
    /// - Note: If devices are already initialized, this method returns immediately without error.
    public func initDevices(completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.initDevices()
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "initDevices", underlyingError: error)))
            }
        }
    }

    /// Sets the logging level for the PipecatClient and its components.
    ///
    /// Use this method to control the verbosity of log messages during development and debugging.
    ///
    /// - Parameter logLevel: The desired log level (e.g., `.debug`, `.info`, `.warn`, `.error`).
    public func setLogLevel(logLevel: LogLevel) {
        Logger.shared.setLogLevel(logLevel: logLevel)
    }

    /// Initializes local media devices such as camera and microphone (async/await).
    ///
    /// This method prepares the device's audio and video hardware for use in the session.
    /// Call this method before attempting to connect to ensure proper media device availability.
    ///
    /// - Throws: An error if device initialization fails due to permissions or hardware issues.
    ///
    /// - Note: If devices are already initialized, this method returns immediately without error.
    public func initDevices() async throws {
        if self.devicesInitialized {
            // There is nothing to do in this case
            return
        }
        try await self.transport.initDevices()
        self.devicesInitialized = true
    }

    private func fetchStartBot<T: Decodable>(startBotParams: APIRequest) async throws -> T {
        var request = URLRequest(url: startBotParams.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Adding the custom headers if they have been provided
        for header in startBotParams.headers {
            for (key, value) in header {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        do {
            if let customBodyParams = startBotParams.requestData {
                request.httpBody = try JSONEncoder().encode(customBodyParams)
            }

            Logger.shared.debug(
                "Fetching from \(startBotParams.endpoint) with body: \(request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "none")"
            )

            // Create a custom URLSession configuration with the timeout from APIRequest
            let urlSession: URLSession
            if let startTimeout = startBotParams.timeout {
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = startTimeout
                config.timeoutIntervalForResource = startTimeout
                urlSession = URLSession(configuration: config)
            } else {
                urlSession = URLSession.shared
            }

            let (data, response) = try await urlSession.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                httpResponse.statusCode >= 200 && httpResponse.statusCode <= 299
            else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                let message = "Error fetching: \(errorMessage)"
                Logger.shared.error(message)
                throw HttpError(message: message)
            }

            let result = try JSONDecoder().decode(T.self, from: data)
            self.startBotParams = startBotParams
            // Pipecat's runner and Pipecat Cloud advertise it in camelCase; snake_case is accepted too.
            let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            self.advertisedFileUploadURL = (fields?["fileUploadUrl"] ?? fields?["file_upload_url"]) as? String
            return result
        } catch {
            Logger.shared.error(error.localizedDescription)
            throw HttpError(message: "Error fetching.", underlyingError: error)
        }
    }

    private func bailIfDisconnected() -> Bool {
        if self.disconnectRequested {
            if self.transport.state() != .disconnecting && self.transport.state() != .disconnected {
                self.disconnect(completion: nil)
            }
            return true
        }
        return false
    }

    /// Initiates bot and retrieves connection parameters (async/await).
    ///
    /// This method sends a POST request to the specified endpoint to request a new bot to run
    /// and obtain the necessary parameters for establishing a transport connection.
    ///
    /// - Parameter startBotParams: API request configuration including endpoint URL, headers, and request data.
    /// - Returns: Transport connection parameters of the specified generic type.
    /// - Throws: `BotAlreadyStartedError` if a session is already active, or `StartBotError` for other failures.
    ///
    /// - Note: The client must be in a disconnected state to call this method.
    public func startBot<T: Decodable>(startBotParams: APIRequest) async throws -> T {
        if self.transport.state() == .authenticating || self.transport.state() == .connecting
            || self.transport.state() == .connected || self.transport.state() == .ready {
            throw BotAlreadyStartedError()
        }
        do {
            self.transport.setState(state: .authenticating)

            // Send POST request to start the bot
            let startBotResult: T = try await fetchStartBot(startBotParams: startBotParams)
            self.transport.setState(state: .authenticated)
            self.delegate?.onBotStarted(botResponse: startBotResult)
            return startBotResult
        } catch {
            self.disconnect(completion: nil)
            self.transport.setState(state: .disconnected)
            throw StartBotError(underlyingError: error)
        }
    }

    /// Initiates bot and retrieves connection parameters (completion-based).
    ///
    /// This method sends a POST request to the specified endpoint to request a new bot to run
    /// and obtain the necessary parameters for establishing a transport connection.
    ///
    /// - Parameters:
    ///   - startBotParams: API request configuration including endpoint URL, headers, and request data.
    ///   - completion: A closure called when the operation completes, containing the result or error.
    ///
    /// - Note: The client must be in a disconnected state to call this method.
    public func startBot<T: Decodable>(
        startBotParams: APIRequest,
        completion: ((Result<T, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                let startBotResult: T = try await self.startBot(startBotParams: startBotParams)
                completion?(.success((startBotResult)))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "start", underlyingError: error)))
            }
        }
    }

    /// Establishes a transport connection with the bot service (async/await).
    ///
    /// This method creates the underlying transport connection using the provided
    /// connection parameters and waits for the bot to signal readiness.
    ///
    /// - Parameter transportParams: Connection parameters obtained from `startBot()`.
    ///
    /// - Note: Devices will be automatically initialized if not already done.
    public func connect(transportParams: TransportConnectionParams) async throws {
        if self.transport.state() == .authenticating || self.transport.state() == .connecting
            || self.transport.state() == .connected || self.transport.state() == .ready {
            throw BotAlreadyStartedError()
        }
        do {
            self.disconnectRequested = false
            if !self.devicesInitialized {
                try await self.initDevices()
            }

            if self.bailIfDisconnected() {
                return
            }

            try await self.transport.connect(transportParams: transportParams)

            if self.bailIfDisconnected() {
                return
            }
        } catch {
            self.disconnect(completion: nil)
            self.transport.setState(state: .disconnected)
            throw StartBotError(underlyingError: error)
        }
    }

    /// Establishes a transport connection with the bot service (completion-based).
    ///
    /// This method creates the underlying transport connection using the provided
    /// connection parameters and waits for the bot to signal readiness.
    ///
    /// - Parameters:
    ///   - transportParams: Connection parameters obtained from `startBot()`.
    ///   - completion: A closure called when the connection attempt completes.
    ///
    /// - Note: Devices will be automatically initialized if not already done.
    public func connect(
        transportParams: TransportConnectionParams,
        completion: ((Result<Void, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                try await self.connect(transportParams: transportParams)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "connect", underlyingError: error)))
            }
        }
    }

    /// Performs bot start request and connection in a single operation (async/await).
    ///
    /// This convenience method combines `startBot()` and `connect()` into a single call,
    /// handling the complete flow from authentication to established connection.
    ///
    /// - Parameter startBotParams: API request configuration for bot authentication.
    /// - Returns: The transport connection parameters used for the connection.
    /// - Throws: Various errors related to authentication or connection failures.
    public func startBotAndConnect<T: StartBotResult>(startBotParams: APIRequest) async throws -> T {
        let startBotResult: T = await try self.startBot(startBotParams: startBotParams)
        let transportParams = try self.transport.transformStartBotResultToConnectionParams(
            startBotParams: startBotParams,
            startBotResult: startBotResult
        )
        await try self.connect(transportParams: transportParams)
        return startBotResult
    }

    /// Performs bot start request and connection in a single operation (completion-based).
    ///
    /// This convenience method combines `startBot()` and `connect()` into a single call,
    /// handling the complete flow from authentication to established connection.
    ///
    /// - Parameters:
    ///   - startBotParams: API request configuration for bot authentication.
    ///   - completion: A closure called when the operation completes with the result.
    public func startBotAndConnect<T: StartBotResult>(
        startBotParams: APIRequest,
        completion: ((Result<T, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                let transportParams: T = try await self.startBotAndConnect(startBotParams: startBotParams)
                completion?(.success((transportParams)))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "startBotAndConnect", underlyingError: error)))
            }
        }
    }

    /// Tracks the bot's delivery, reporting each change. A delivery is a set, so the same names in another order
    /// are no change.
    private func setBotDelivery(_ delivery: [String]?) {
        let previous = self.botDelivery
        if delivery.map(Set.init) == previous.map(Set.init) {
            return
        }
        self.botDelivery = delivery
        self.delegate?.onBotDeliveryUpdated(data: BotDeliveryUpdatedData(delivery: delivery, previous: previous))
    }

    /// Disconnects from the active RTVI session (async/await).
    ///
    /// This method gracefully closes the transport connection, cleans up resources,
    /// and transitions the client to a disconnected state.
    ///
    /// - Throws: An error if the disconnection process fails.
    ///
    /// - Note: This method is safe to call multiple times and when already disconnected.
    public func disconnect() async throws {
        self.transport.setState(state: .disconnecting)
        self.disconnectRequested = true
        self.setBotDelivery(nil)
        self.flowNode = nil
        self.handledToolCallIDs.removeAll()
        self.botVersion = [0, 0, 0]
        self.startBotParams = nil
        self.advertisedFileUploadURL = nil
        try await self.transport.disconnect()
        self.messageDispatcher.disconnect()
    }

    /// Disconnects from the active RTVI session (completion-based).
    ///
    /// This method gracefully closes the transport connection, cleans up resources,
    /// and transitions the client to a disconnected state.
    ///
    /// - Parameter completion: A closure called when the disconnection completes.
    ///
    /// - Note: This method is safe to call multiple times and when already disconnected.
    public func disconnect(completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.disconnect()
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "disconnect", underlyingError: error)))
            }
        }
    }

    /// The node the bot's conversation flow is in, from its latest `flow-node-entered` message (RTVI 2.4.0+):
    /// `nil` before the first, for a bot without a flow, and once disconnected.
    public private(set) var flowNode: FlowNodeEnteredData?

    /// The current connection state of the transport layer.
    public var state: TransportState {
        self.transport.state()
    }

    /// Returns `true` if the client is connected and ready for communication.
    ///
    /// This is a convenience method that checks if the current state is either
    /// `.connected` or `.ready`, indicating an active session.
    ///
    /// - Returns: `true` if connected, `false` otherwise.
    public func connected() -> Bool {
        return [.connected, .ready].contains(self.transport.state())
    }

    /// The version string of the PipecatClient library.
    ///
    /// Use this property for debugging, logging, or displaying version information in your app.
    public var version: String {
        PipecatClient.libraryVersion
    }

    /// Returns a list of all available audio input devices.
    ///
    /// Query this property to present microphone selection options to users
    /// or to programmatically select specific audio input devices.
    ///
    /// - Returns: An array of `MediaDeviceInfo` objects representing available microphones.
    public func getAllMics() -> [MediaDeviceInfo] {
        return self.transport.getAllMics()
    }

    /// Returns a list of all available video input devices.
    ///
    /// Query this property to present camera selection options to users
    /// or to programmatically select specific video input devices.
    ///
    /// - Returns: An array of `MediaDeviceInfo` objects representing available cameras.
    public func getAllCams() -> [MediaDeviceInfo] {
        return self.transport.getAllCams()
    }

    /// Returns a list of all available audio output devices.
    ///
    /// - Returns: An array of `MediaDeviceInfo` objects representing available speakers.
    ///
    /// - Note: On mobile devices, microphone and speaker may be detected as the same device.
    public func getAllSpeakers() -> [MediaDeviceInfo] {
        // On mobile devices, the microphone and speaker are detected as the same audio device.
        self.transport.getAllMics()
    }

    /// The currently selected audio input device.
    ///
    /// This property returns the microphone currently being used for audio capture,
    /// or `nil` if no microphone is selected or available.
    public var selectedMic: MediaDeviceInfo? {
        return self.transport.selectedMic()
    }

    /// The currently selected video input device.
    ///
    /// This property returns the camera currently being used for video capture,
    /// or `nil` if no camera is selected or available.
    public var selectedCam: MediaDeviceInfo? {
        return self.transport.selectedCam()
    }

    /// The currently selected audio output device.
    ///
    /// This property returns the speaker currently being used for audio output,
    /// or `nil` if no speaker is selected or available.
    ///
    /// - Note: On mobile devices, this returns the same device as `selectedMic`.
    public var selectedSpeaker: MediaDeviceInfo? {
        // On mobile devices, the microphone and speaker are detected as the same audio device.
        return self.transport.selectedMic()
    }

    /// Switches to the specified audio input device (async/await).
    ///
    /// Use this method to programmatically change the active microphone during a session.
    ///
    /// - Parameter micId: The unique identifier of the desired microphone device.
    /// - Throws: An error if the device switch fails or the device is not available.
    public func updateMic(micId: MediaDeviceId) async throws {
        try await self.transport.updateMic(micId: micId)
    }

    /// Switches to the specified audio input device (completion-based).
    ///
    /// Use this method to programmatically change the active microphone during a session.
    ///
    /// - Parameters:
    ///   - micId: The unique identifier of the desired microphone device.
    ///   - completion: A closure called when the device switch completes.
    public func updateMic(micId: MediaDeviceId, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.updateMic(micId: micId)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "updateMic", underlyingError: error)))
            }
        }
    }

    /// Switches to the specified video input device (async/await).
    ///
    /// Use this method to programmatically change the active camera during a session.
    ///
    /// - Parameter camId: The unique identifier of the desired camera device.
    /// - Throws: An error if the device switch fails or the device is not available.
    public func updateCam(camId: MediaDeviceId) async throws {
        try await self.transport.updateCam(camId: camId)
    }

    /// Switches to the specified video input device (completion-based).
    ///
    /// Use this method to programmatically change the active camera during a session.
    ///
    /// - Parameters:
    ///   - camId: The unique identifier of the desired camera device.
    ///   - completion: A closure called when the device switch completes.
    public func updateCam(camId: MediaDeviceId, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.updateCam(camId: camId)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "updateCam", underlyingError: error)))
            }
        }
    }

    /// Switches to the specified audio output device (async/await).
    ///
    /// Use this method to programmatically change the active speaker during a session.
    ///
    /// - Parameter speakerId: The unique identifier of the desired speaker device.
    /// - Throws: An error if the device switch fails or the device is not available.
    ///
    /// - Note: On mobile devices, this affects the same device as `updateMic()`.
    public func updateSpeaker(speakerId: MediaDeviceId) async throws {
        // On mobile devices, the microphone and speaker are detected as the same audio device.
        try await self.transport.updateMic(micId: speakerId)
    }

    /// Switches to the specified audio output device (completion-based).
    ///
    /// Use this method to programmatically change the active speaker during a session.
    ///
    /// - Parameters:
    ///   - speakerId: The unique identifier of the desired speaker device.
    ///   - completion: A closure called when the device switch completes.
    ///
    /// - Note: On mobile devices, this affects the same device as `updateMic()`.
    public func updateSpeaker(speakerId: MediaDeviceId, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.updateSpeaker(speakerId: speakerId)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "updateSpeaker", underlyingError: error)))
            }
        }
    }

    /// Enables or disables the audio input device (async/await).
    ///
    /// Use this method to mute/unmute the microphone during a session without changing the selected device.
    ///
    /// - Parameter enable: `true` to enable (unmute) the microphone, `false` to disable (mute).
    /// - Throws: An error if the operation fails.
    public func enableMic(enable: Bool) async throws {
        try await self.transport.enableMic(enable: enable)
    }

    /// Enables or disables the audio input device (completion-based).
    ///
    /// Use this method to mute/unmute the microphone during a session without changing the selected device.
    ///
    /// - Parameters:
    ///   - enable: `true` to enable (unmute) the microphone, `false` to disable (mute).
    ///   - completion: A closure called when the operation completes.
    public func enableMic(enable: Bool, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.enableMic(enable: enable)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "enableMic", underlyingError: error)))
            }
        }
    }

    /// Enables or disables the video input device (async/await).
    ///
    /// Use this method to show/hide video during a session without changing the selected camera.
    ///
    /// - Parameter enable: `true` to enable (show) the camera, `false` to disable (hide).
    /// - Throws: An error if the operation fails.
    public func enableCam(enable: Bool) async throws {
        try await self.transport.enableCam(enable: enable)
    }

    /// Enables or disables the video input device (completion-based).
    ///
    /// Use this method to show/hide video during a session without changing the selected camera.
    ///
    /// - Parameters:
    ///   - enable: `true` to enable (show) the camera, `false` to disable (hide).
    ///   - completion: A closure called when the operation completes.
    public func enableCam(enable: Bool, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.enableCam(enable: enable)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "enableCam", underlyingError: error)))
            }
        }
    }

    /// Indicates whether the microphone is currently enabled (unmuted).
    ///
    /// - Returns: `true` if the microphone is enabled and capturing audio, `false` if muted.
    public var isMicEnabled: Bool {
        self.transport.isMicEnabled()
    }

    /// Indicates whether the camera is currently enabled (showing video).
    ///
    /// - Returns: `true` if the camera is enabled and capturing video, `false` if hidden.
    public var isCamEnabled: Bool {
        self.transport.isCamEnabled()
    }

    // TODO: need to add support for screen share in the future
    /// Enables or disables the video input device.
    /*public func enableScreenShare(enable: Bool) async throws {
    }
    public var isScreenShareEnabled: Bool {
    }*/

    /// Returns the current media tracks for all participants in the session.
    ///
    /// This property provides access to the audio and video streams for both local and remote participants.
    /// Use this to implement custom UI components for displaying participant media.
    ///
    /// - Returns: A `Tracks` object containing local and remote media track information, or `nil` if not connected.
    public var tracks: Tracks? {
        return self.transport.tracks()
    }

    /// Releases all resources and cleans up the PipecatClient instance.
    ///
    /// Call this method when you're finished with the client to ensure proper cleanup
    /// of media devices, network connections, and other system resources.
    ///
    /// - Important: After calling this method, the client instance should not be used further.
    public func release() {
        self.transport.release()
    }

    func assertReady() throws {
        if self.state != .ready {
            throw BotNotReadyError()
        }
    }

    // ------ Messages
    func sendMessage(msg: RTVIMessageOutbound) throws {
        try self.transport.sendMessage(message: msg)
    }

    func sendMessage(msg: RTVIMessageOutbound, completion: ((Result<Void, AsyncExecutionError>) -> Void)?) {
        Task {
            do {
                try await self.sendMessage(msg: msg)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "sendMessage", underlyingError: error)))
            }
        }
    }

    func dispatchMessage<T: Decodable>(message: RTVIMessageOutbound) async throws -> T {
        let voiceMessageResponse = try await self.messageDispatcher.dispatchAsync(message: message)
        return try JSONDecoder().decode(T.self, from: Data(voiceMessageResponse.data!.utf8))
    }

    /// Sends a one-way message to the bot without expecting a response.
    ///
    /// Use this method to send fire-and-forget messages or notifications to the bot.
    ///
    /// - Parameters:
    ///   - msgType: A string identifier for the message type.
    ///   - data: Optional message payload data.
    /// - Throws: `BotNotReadyError` if the bot is not ready, or other transport-related errors.
    public func sendClientMessage(msgType: String, data: Value? = nil) throws {
        try self.assertReady()
        try self.sendMessage(msg: .clientMessage(msgType: msgType, data: data))
    }

    /// Sends a request message to the bot and waits for a response (async/await).
    ///
    /// Use this method for request-response communication patterns with the bot.
    ///
    /// - Parameters:
    ///   - msgType: A string identifier for the request type.
    ///   - data: Optional request payload data.
    /// - Returns: The bot's response as `ClientMessageData`.
    /// - Throws: `BotNotReadyError` if the bot is not ready, or other communication errors.
    public func sendClientRequest(msgType: String, data: Value? = nil) async throws -> ClientMessageData {
        try self.assertReady()
        return try await self.dispatchMessage(
            message: .clientMessage(msgType: msgType, data: data)
        )
    }

    /// Sends a request message to the bot and waits for a response (completion-based).
    ///
    /// Use this method for request-response communication patterns with the bot.
    ///
    /// - Parameters:
    ///   - msgType: A string identifier for the request type.
    ///   - data: Optional request payload data.
    ///   - completion: A closure called when the response is received or an error occurs.
    public func sendClientRequest(
        msgType: String,
        data: Value? = nil,
        completion: ((Result<ClientMessageData, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                let response = try await self.sendClientRequest(msgType: msgType, data: data)
                completion?(.success((response)))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "sendClientRequest", underlyingError: error)))
            }
        }
    }

    /// Appends a message to the bot's LLM conversation context (async/await).
    ///
    /// This method programmatically adds a message to the Large Language Model's conversation history,
    /// allowing you to inject user context, assistant responses, or other relevant
    /// information that will influence the bot's subsequent responses.
    ///
    /// The context message becomes part of the LLM's memory for the current session and will be
    /// considered when generating future responses.
    ///
    /// - Parameter message: An `LLMContextMessage` containing the role (user, assistant),
    ///   content to add to the conversation context and a flag for whether the bot should respond immediately.
    /// - Throws:
    ///   - `BotNotReadyError` if the bot is not in a ready state to accept context updates
    ///   - Communication errors if the message fails to send or receive a response
    ///
    /// - Important: The bot must be in a `.ready` state for this method to succeed.
    /// - Note: Context messages persist only for the current session and are cleared when disconnecting.
    @available(*, deprecated, message: "Use sendText() instead. This method will be removed in a future version.")
    public func appendToContext(message: LLMContextMessage) async throws {
        try self.assertReady()
        try self.sendMessage(msg: .appendToContext(msg: message))
    }

    /// Appends a message to the bot's LLM conversation context (completion-based).
    ///
    /// This method programmatically adds a message to the Large Language Model's conversation history,
    /// allowing you to inject user context, assistant responses, or other relevant
    /// information that will influence the bot's subsequent responses.
    ///
    /// The context message becomes part of the LLM's memory for the current session and will be
    /// considered when generating future responses.
    ///
    /// - Parameters:
    ///   - message: An `LLMContextMessage` containing the role (user, assistant),
    ///     content to add to the conversation context and a flag for whether the bot should respond immediately.
    ///   - completion: A closure called when the context update operation completes.
    ///     Contains a `Result<Value, AsyncExecutionError>` with either the bot's acknowledgment
    ///     response or an error describing what went wrong.
    ///
    /// - Important: The bot must be in a `.ready` state for this method to succeed.
    /// - Note: Context messages persist only for the current session and are cleared when disconnecting.
    @available(*, deprecated, message: "Use sendText() instead. This method will be removed in a future version.")
    public func appendToContext(
        message: LLMContextMessage,
        completion: ((Result<Void, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                try await self.appendToContext(message: message)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "appendToContext", underlyingError: error)))
            }
        }
    }

    /// Sends a text message to the bot for processing.
    ///
    /// This method sends a text message directly to the bot, which will be processed by the
    /// Large Language Model and may generate a spoken response. Unlike `appendToContext()`,
    /// this method defaults to `run_immediately = true`, meaning the bot will process and
    /// respond to the message immediately.
    ///
    /// - Parameters:
    ///   - content: The text content to send to the bot for processing.
    ///   - options: Optional `SendTextOptions` to customize the message behavior.
    /// - Throws:
    ///   - `BotNotReadyError` if the bot is not in a ready state to accept messages
    ///   - Communication errors if the message fails to send
    ///
    /// - Important: The bot must be in a `.ready` state for this method to succeed.
    /// - Note: This is the preferred method for sending text messages to the bot.
    public func sendText(content: String, options: SendTextOptions? = nil) throws {
        try self.assertReady()
        try self.sendMessage(msg: .sendText(content: content, options: options))
    }

    /// Sends a file to the bot, with text that goes with it, such as a question about it (async/await).
    ///
    /// The bot's LLM receives the file as part of the user's message. A file can be sent with its content, or as a
    /// URL the bot fetches it from. A file whose message is larger than the transport sends is uploaded first, to
    /// the `fileUploadUrl` the start-bot response advertised or else `PipecatClientOptions.fileUploadEndpoint`, and
    /// sent as the URL the upload returns.
    ///
    /// - Parameters:
    ///   - file: The file, such as `RTVIFile(data:format:name:)` or `RTVIFile(url:format:name:)`.
    ///   - content: Text that goes with the file.
    ///   - options: Optional `SendFileOptions` to customize how the bot handles the file.
    /// - Throws:
    ///   - `BotNotReadyError` if the bot is not in a ready state to accept messages
    ///   - `UnsupportedFeatureError` if the bot speaks an RTVI protocol older than 2.2.0
    ///   - `OtherError` if the file must be uploaded and there is nowhere to upload it
    ///   - `HttpError` if the upload fails
    ///   - Communication errors if the message fails to send
    public func sendFile(file: RTVIFile, content: String, options: SendFileOptions? = nil) async throws {
        try self.assertReady()
        if !self.botSupports(major: 2, minor: 2) {
            throw UnsupportedFeatureError(feature: "sendFile", source: "bot", message: "requires RTVI protocol 2.2.0+")
        }
        var message = try RTVIMessageOutbound.sendFile(file: file, content: content, options: options)
        if case .fileBytes(let bytes) = file.source,
            try JSONEncoder().encode(message).count > self.transport.maxMessageSize,
            let data = Data(base64Encoded: bytes.bytes) {
            let uploaded = try await self.uploadFile(data: data, format: file.format, name: file.name)
            message = try .sendFile(
                file: RTVIFile(format: file.format, source: uploaded.source, name: file.name ?? uploaded.name),
                content: content,
                options: options
            )
        }
        try self.sendMessage(msg: message)
    }

    /// Sends a file to the bot, with text that goes with it, such as a question about it (completion-based).
    ///
    /// - Parameters:
    ///   - file: The file, such as `RTVIFile(data:format:name:)` or `RTVIFile(url:format:name:)`.
    ///   - content: Text that goes with the file.
    ///   - options: Optional `SendFileOptions` to customize how the bot handles the file.
    ///   - completion: A closure called when the file has been sent, or with the error that stopped it.
    public func sendFile(
        file: RTVIFile,
        content: String,
        options: SendFileOptions? = nil,
        completion: ((Result<Void, AsyncExecutionError>) -> Void)?
    ) {
        Task {
            do {
                try await self.sendFile(file: file, content: content, options: options)
                completion?(.success(()))
            } catch {
                completion?(.failure(AsyncExecutionError(functionName: "sendFile", underlyingError: error)))
            }
        }
    }

    /// Uploads a file with a multipart `POST`, which answers with the file as `send-file` takes it, by its URL.
    /// The upload carries the start-bot request's headers, such as its authorization, and its timeout.
    private func uploadFile(data: Data, format: String, name: String?) async throws -> RTVIFile {
        // The backend's advertisement wins over the option: only the backend can mint a session-scoped route.
        guard let endpoint = self.advertisedFileUploadURL ?? self.options.fileUploadEndpoint?.relativeString else {
            throw OtherError(
                message:
                    "Unable to determine upload URL: the start-bot response did not advertise a fileUploadUrl and no fileUploadEndpoint is set in PipecatClientOptions (file uploads may be disabled on the server)"
            )
        }
        guard let url = URL(string: endpoint, relativeTo: self.startBotParams?.endpoint)?.absoluteURL,
            url.scheme != nil
        else {
            throw OtherError(message: "Unable to resolve upload URL \"\(endpoint)\" without a startBot endpoint")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for header in self.startBotParams?.headers ?? [] {
            for (key, value) in header {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        if let timeout = self.startBotParams?.timeout {
            request.timeoutInterval = timeout
        }
        let boundary = "pipecat-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // A line break would end the part's header line, so neither the name nor the format may hold one.
        let headerValue = { (value: String) in value.components(separatedBy: .newlines).joined() }
        let filename = headerValue(name ?? "uploaded_file").replacingOccurrences(of: "\"", with: "'")
        var body = Data(
            """
            --\(boundary)\r
            Content-Disposition: form-data; name="file"; filename="\(filename)"\r
            Content-Type: \(headerValue(format))\r
            \r

            """.utf8
        )
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let message = "Error uploading the file: \(String(data: responseData, encoding: .utf8) ?? "Unknown error")"
            Logger.shared.error(message)
            throw HttpError(message: message)
        }
        return try JSONDecoder().decode(RTVIFile.self, from: responseData)
    }

    /// Sends DTMF keypresses to the bot, such as `"123#"`.
    ///
    /// A bot of RTVI 2.1.0 or later receives the keys in one message; a bot of 2.0.x receives a message a key.
    ///
    /// - Parameter dtmf: The keys, in order: `0`-`9`, `*` or `#`.
    /// - Throws:
    ///   - `BotNotReadyError` if the bot is not in a ready state to accept messages
    ///   - `OtherError` if `dtmf` is empty or has a character that isn't a key
    ///   - `UnsupportedFeatureError` if the bot speaks an RTVI protocol older than 2.0.0
    ///   - Communication errors if the message fails to send
    public func sendDTMF(dtmf: String) throws {
        try self.assertReady()
        let keys = Set("0123456789*#")
        if dtmf.isEmpty || !dtmf.allSatisfy(keys.contains) {
            throw OtherError(message: "Invalid DTMF sequence \"\(dtmf)\". Only 0-9, * and # are allowed.")
        }
        if !self.botSupports(major: 2, minor: 0) {
            throw UnsupportedFeatureError(feature: "DTMF", source: "bot", message: "requires RTVI protocol 2.0.0+")
        }
        let buttons = dtmf.map { KeypadEntry(rawValue: String($0)) }
        if self.botSupports(major: 2, minor: 1) {
            try self.sendMessage(msg: .dtmf(buttons: buttons))
        } else {
            for button in buttons {
                try self.sendMessage(msg: .dtmf(button: button))
            }
        }
    }

    /// Whether the bot speaks an RTVI protocol at least as new as a major and minor version.
    private func botSupports(major: Int, minor: Int) -> Bool {
        let botMajor = self.botVersion.first ?? 0
        let botMinor = self.botVersion.count > 1 ? self.botVersion[1] : 0
        return botMajor > major || (botMajor == major && botMinor >= minor)
    }

    /// Sends a disconnect signal to the bot while maintaining the transport connection.
    ///
    /// This method instructs the bot to gracefully end the current conversation session
    /// and clean up its internal state, but keeps the underlying transport connection
    /// (WebRTC, WebSocket, etc.) active. This is different from `disconnect()` which
    /// closes the entire connection.
    ///
    /// - Throws:
    ///   - `BotNotReadyError` if the bot is not in a ready state to accept the disconnect command
    ///   - Transport errors if the disconnect message fails to send
    ///
    /// - Important: The bot must be in a `.ready` state for this method to succeed.
    /// - Note: This method sends a fire-and-forget message and does not wait for acknowledgment.
    ///   The bot state change will be reflected through delegate callbacks.
    /// - SeeAlso: `disconnect()` for closing the entire transport connection.
    public func disconnectBot() throws {
        try self.assertReady()
        try self.sendMessage(
            msg: .disconnectBot()
        )
    }

    /// Registers a function call handler for a specific function name.
    ///
    /// When the bot calls a function with the specified name, the callback runs with the call's
    /// arguments, and the result it's given is sent back to the bot. The bot reports a call's function
    /// name and arguments only when its report level for the function allows it: in Pipecat, at least
    /// `RTVIFunctionCallReportLevel.ARGUMENTS` in `RTVIObserverParams.function_call_report_level`. A call the bot
    /// reports without its arguments doesn't run the callback, and logs a warning.
    ///
    /// - Parameters:
    ///   - functionName: The name of the function to handle.
    ///   - callback: The callback to invoke when this function is called.
    public func registerFunctionCallHandler(
        functionName: String,
        callback: @escaping FunctionCallCallback
    ) {
        functionCallCallbacks[functionName] = callback
    }

    /// Unregisters a function call handler for a specific function name.
    ///
    /// After calling this method, the client no longer answers calls to the function.
    ///
    /// - Parameter functionName: The name of the function to unregister.
    public func unregisterFunctionCallHandler(functionName: String) {
        functionCallCallbacks.removeValue(forKey: functionName)
    }

    /// Unregisters all function call handlers.
    ///
    /// After calling this method, the client no longer answers any function call.
    public func unregisterAllFunctionCallHandlers() {
        functionCallCallbacks.removeAll()
    }

}
