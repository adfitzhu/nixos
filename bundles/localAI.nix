{ config, pkgs, lib, ... }:

let
  litellmConfig = pkgs.writeText "litellm-config.yaml" ''
model_list:
  - model_name: local-agent
    litellm_params:
      model: openai/qwen3.5-9b
      # model: openai/gemma-4-e4b-it
      api_base: http://127.0.0.1:8081/v1
      api_key: "not-needed"
      timeout: 60

  # Distinguishes an explicit privacy choice from routine local work.
  - model_name: local-only
    litellm_params:
      model: openai/qwen3.5-9b
      api_base: http://127.0.0.1:8081/v1
      api_key: "not-needed"
      timeout: 60

  # Account-wide OpenRouter privacy settings are the primary controls.
  # These request preferences are defense-in-depth; trusted
  # clients with the master key can override LiteLLM routing and preferences.
  # OpenRouter can choose and fall back between eligible providers. Price
  # ceilings are USD per million input/output tokens, not spending budgets.
  - model_name: cloud-cheap
    litellm_params:
      model: openrouter/deepseek/deepseek-v4.1-flash-1214
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        provider:
          data_collection: deny
          zdr: true
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 0.10, completion: 0.50 }

  - model_name: cloud-strong
    litellm_params:
      model: openrouter/moonshotai/kimi-k3.1-pro
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        provider:
          data_collection: deny
          zdr: true
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 2.00, completion: 10.00 }

  - model_name: cloud-sensitive
    litellm_params:
      model: openrouter/deepseek/deepseek-v4.1-flash-1214:tee
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        provider:
          data_collection: deny
          zdr: true
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 0.75, completion: 1.75 }

  # Auto routers analyze prompts using a decision model on OpenRouter's own
  # key, outside the request's provider settings. Its ZDR status is unverified;
  # use these explicitly selected aliases for non-sensitive content only.
  # The low tier prioritizes cost; max_price limits token rates, not spending.
  # Account-wide privacy settings can be stricter than these preferences.
  - model_name: cloud-auto
    litellm_params:
      model: openrouter/openrouter/auto
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        plugins: [{ id: auto-router, cost_tier: low }]
        provider:
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 2.00, completion: 10.00 }

  - model_name: cloud-auto-zdr
    litellm_params:
      model: openrouter/openrouter/auto
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        plugins: [{ id: auto-router, cost_tier: low }]
        provider:
          data_collection: deny
          zdr: true
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 2.00, completion: 10.00 }

  - model_name: cloud-auto-code
    litellm_params:
      model: openrouter/openrouter/auto-code
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        plugins: [{ id: auto-router, cost_tier: low }]
        provider:
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 2.00, completion: 10.00 }

  - model_name: cloud-auto-code-zdr
    litellm_params:
      model: openrouter/openrouter/auto-code
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        plugins: [{ id: auto-router, cost_tier: low }]
        provider:
          data_collection: deny
          zdr: true
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 2.00, completion: 10.00 }

  # Free router: non-sensitive content only; local fallback, never paid cloud.
  - model_name: cloud-free
    litellm_params:
      model: openrouter/openrouter/free
      api_key: os.environ/OPENROUTER_API_KEY
      timeout: 180
      extra_body:
        provider:
          require_parameters: true
          allow_fallbacks: true
          max_price: { prompt: 0, completion: 0, request: 0 }

router_settings:
  num_retries: 1
  fallbacks:
    - cloud-strong: [cloud-cheap, local-agent]
    - cloud-cheap: [local-agent]
    - cloud-sensitive: [local-agent]
    - cloud-auto: [local-agent]
    - cloud-auto-zdr: [local-agent]
    - cloud-auto-code: [local-agent]
    - cloud-auto-code-zdr: [local-agent]
    - cloud-free: [local-agent]

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
  '';
in
{
  # Local AI bundle with Intel Arc A770 GPU acceleration
  # Architecture:
  #   - llama.cpp Vulkan: resident local inference
  #   - Open WebUI: ChatGPT-like web interface
  #   - LiteLLM: Unified OpenAI-compatible API

  services.llama-cpp = {
    enable = true;
    package = pkgs.llama-cpp-vulkan;
    host = "127.0.0.1";
    port = 8081;
    openFirewall = false;
    model = pkgs.fetchurl {
      url = "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/3885219b6810b007914f3a7950a8d1b469d598a5/Qwen3.5-9B-Q4_K_M.gguf";
      hash = "sha256-A7dHJ6hgpWM44ELEQguz8Esv7Fc0F19MufqFPa9St+g=";
    };
    # model = pkgs.fetchurl {
    #   url = "https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF/resolve/bfc15c382204943c3a8fff0c750b94ae2364d7a3/gemma-4-E4B-it-Q4_K_M.gguf";
    #   hash = "sha256-haiWoEdVPoQvJSl+5bAx1k/zAUfZxK8XseSzlM0fq4c=";
    # };
    extraFlags = [
      "--device" "Vulkan0" # Verified as the Arc A770 with --list-devices.
      "--alias" "qwen3.5-9b"
      # "--alias" "gemma-4-e4b-it"
      "-c" "65536"
      "-ngl" "99"
      "--parallel" "1"
      "--flash-attn" "on"
      "--cache-type-k" "q8_0"
      "--cache-type-v" "q8_0"
      "--jinja"
      "--no-mmproj"
      "--cache-ram" "2048"
    ];
  };

  # The module uses DynamicUser and PrivateDevices=false already. Preserve the
  # render supplementary group across the user namespace for /dev/dri access.
  systemd.services.llama-cpp.serviceConfig = {
    SupplementaryGroups = [ "render" ];
    PrivateUsers = lib.mkForce "identity";
  };

  # Docker containers for AI stack
  virtualisation.docker.enable = true;
  virtualisation.oci-containers = {
    backend = "docker";
    containers = {
      # Open WebUI - ChatGPT-like interface
      open-webui = {
        image = "ghcr.io/open-webui/open-webui:main";
        autoStart = true;
        volumes = [
          "open-webui:/app/backend/data"
        ];
        extraOptions = [
          "--network=host"  # Reach LiteLLM, Speaches, and SearXNG locally.
        ];
        environment = {
          PORT = "3000";  # Run on port 3000 since we're using host networking
          ENABLE_OLLAMA_API = "false";
          OPENAI_API_BASE_URLS = "http://127.0.0.1:4000/v1";
          ENABLE_OPENAI_API = "true";
          ENABLE_MODEL_FILTER = "false";
          # Web search via SearXNG
          ENABLE_RAG_WEB_SEARCH = "true";
          RAG_WEB_SEARCH_ENGINE = "searxng";
          SEARXNG_QUERY_URL = "http://127.0.0.1:8080/search?q=<query>&format=json";
          # Audio: Use Speaches for TTS (OpenAI-compatible)
          AUDIO_TTS_ENGINE = "openai";
          AUDIO_TTS_OPENAI_API_BASE_URL = "http://127.0.0.1:8000/v1";
          AUDIO_TTS_OPENAI_API_KEY = "not-needed";
          AUDIO_TTS_MODEL = "speaches-ai/Kokoro-82M-v1.0-ONNX";  # Full model ID required
          AUDIO_TTS_VOICE = "af_heart";  # Kokoro voice (natural female)
          # Audio: Use Speaches for STT (OpenAI-compatible)
          AUDIO_STT_ENGINE = "openai";
          AUDIO_STT_OPENAI_API_BASE_URL = "http://127.0.0.1:8000/v1";
          AUDIO_STT_OPENAI_API_KEY = "not-needed";
          AUDIO_STT_MODEL = "Systran/faster-whisper-small.en";  # Full model ID required
        };
      };

      # LiteLLM proxy - OpenAI-compatible API aggregator
      litellm-proxy = {
        image = "ghcr.io/berriai/litellm:main-latest";
        autoStart = true;
        # Runtime secret file; its contents never enter the Nix store.
        environmentFiles = [ "/vol/secrets/litellm.env" ];
        volumes = [
          "${litellmConfig}:/app/config/config.yaml:ro"
        ];
        extraOptions = [
          "--network=host"  # Reach the local llama.cpp server.
        ];
        environment = {
          PORT = "4000";
        };
        cmd = [ "--config" "/app/config/config.yaml" "--port" "4000" ];
      };

      # Speaches - Combined TTS + STT server (OpenAI-compatible)
      # Includes Piper TTS, Kokoro TTS (#1 ranked), and Faster-Whisper STT
      # Access at: http://localhost:8000
      # Note: CPU-only for now - Whisper has no Intel GPU support in Docker yet
      # Piper TTS is designed for CPU and is very fast anyway
      speaches = {
        image = "ghcr.io/speaches-ai/speaches:latest-cpu";
        autoStart = true;
        volumes = [
          "speaches-cache:/home/ubuntu/.cache/huggingface/hub"
        ];
        extraOptions = [
          "--network=host"
        ];
        environment = {
          # Use environment variables for config (double underscore for nested)
          UVICORN_HOST = "0.0.0.0";
          UVICORN_PORT = "8000";
          # Model settings - keep models loaded to avoid cold start delays
          STT_MODEL_TTL = "-1";  # Never unload STT model
          TTS_MODEL_TTL = "-1";  # Never unload TTS model
          # Enable VAD for better transcription
          _UNSTABLE_VAD_FILTER = "true";
          LOG_LEVEL = "info";
          # Preload Kokoro TTS and Whisper STT models
          PRELOAD_MODELS = ''["speaches-ai/Kokoro-82M-v1.0-ONNX", "Systran/faster-whisper-base.en", "Systran/faster-whisper-small.en"]'';
        };
      };

      # SearXNG - Self-hosted meta-search engine for web search
      # Access at: http://localhost:8080
      searxng = {
        image = "searxng/searxng:latest";
        autoStart = true;
        volumes = [
          "/var/lib/searxng/settings.yml:/etc/searxng/settings.yml:ro"
        ];
        extraOptions = [
          "--network=host"
        ];
        environment = {
          SEARXNG_BASE_URL = "http://localhost:8080";
        };
      };

    };
  };

  # Intel Arc GPU compute stack
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
    extraPackages = with pkgs; [
      intel-compute-runtime
      intel-media-driver
      vpl-gpu-rt
      level-zero
      intel-gmmlib
      openvino
    ];
  };

  # Ensure render group exists
  users.groups.render = {};

  # Provision LiteLLM credentials separately; they must not enter the Nix store.
  systemd.tmpfiles.rules = [
    "d /vol/secrets 0750 root root - -"
    "f /vol/secrets/litellm.env 0600 root root - -"
  ];

  # The proxy must wait for the filesystem containing its runtime credentials.
  systemd.services.docker-litellm-proxy.unitConfig.RequiresMountsFor = [ "/vol" ];

  # System packages and helper tools
  environment.systemPackages = with pkgs; [
    intel-gpu-tools  # Provides intel_gpu_top
    nvtopPackages.intel  # Alternative GPU monitor
    clinfo
    vulkan-tools
  ];

  # Firewall configuration
  networking.firewall.allowedTCPPorts = [
    4000   # LiteLLM (OpenAI-compatible)
    3000   # Open WebUI
    8000   # Speaches TTS/STT API
    8080   # SearXNG web search
  ];

  # System optimizations for AI
  boot.kernel.sysctl = {
    "kernel.shmmax" = 68719476736;
    "kernel.shmall" = 4294967296;
  };
}
