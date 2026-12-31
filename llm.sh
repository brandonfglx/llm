#!/usr/bin/env bash
# llm - llama-server staging script (bash; formerly zsh).

set -e # exit on command error

if [[ $# -eq 0 ]]; then
	echo "Error: No arguments found (use '-h' for more info)" >&2
	exit 1
fi

# default ref_dir
ref_dir="/usr/local/llm"
mmproj="none"

# relative to ref_dir
thinking_file="thinking.txt"
thinking_enabled=0

# mcp config vars
skip_to_mcp=0
ref_mcp="mcp-server-config.json"
mcp_enabled=0
mcp_fp=""
mcp_port="8034"
ref_builtin="builtin-server-config.json"
builtin=""
builtin_fp=""

# additional configs
add_configs=""
settings_fp="settings.json"
settings="enabled"
# collected separately from $config so paths containing spaces are
# passed as single arguments at exec time
settings_args=()
mmproj_args=()

# Prompt and return 0 only on y/Y. On a terminal, read a single
# character without waiting for Enter (temporarily disabling
# canonical mode, as zsh `read -q` did); otherwise read one
# character from stdin, so piped input works too. EOF/error
# returns non-zero, and callers must treat that as "no".
confirm_yes() {
	local reply="" old_stty=""
	printf "%s" "$1"
	if [[ -t 0 ]]; then
		old_stty=$(stty -g 2>/dev/null || true)
		if [[ -n "$old_stty" ]]; then
			stty -echo -icanon 2>/dev/null || true
		fi
		IFS= read -r -n 1 reply || true
		if [[ -n "$old_stty" ]]; then
			stty "$old_stty" 2>/dev/null || true
		fi
	else
		IFS= read -r -n 1 reply || true
	fi
	case "$reply" in
		y|Y) return 0 ;;
		*) return 1 ;;
	esac
}

# Resolve $ref_mcp / $ref_builtin to the first (sorted) match as
# scalars, so paths with spaces or case-variant duplicates cannot
# be joined into one bogus pathname.
load_mcp_configs() {
	mcp_fp=""
	builtin_fp=""
	if [[ -d "$ref_dir" ]]; then
		mcp_fp=$(find "$ref_dir" -maxdepth 1 -type f -iname "$ref_mcp" -print 2>/dev/null | sort | head -n 1)
		builtin_fp=$(find "$ref_dir" -maxdepth 1 -type f -iname "$ref_builtin" -print 2>/dev/null | sort | head -n 1)
	fi
}

# Start mcp-proxy in the background, wait for its server URLs, and
# arrange cleanup. Used for both -m (standalone) and -s (with server).
start_mcp_proxy() {
	local i
	if ! command -v uvx >/dev/null 2>&1; then
		echo "Error: uvx not found in PATH (required for mcp-proxy)" >&2
		exit 1
	fi

	echo "Starting mcp-proxy with $mcp_fp..."

	# Make a log file and make uvx a background process
	mcp_log=$(mktemp)
	uvx --with "mcp<2" mcp-proxy --named-server-config "$mcp_fp" \
		--allow-origin "*" --port "$mcp_port" --stateless > "$mcp_log" 2>&1 &
	mcp_pid=$!

	# Cleanup on exit/interrupt -- set up before waiting, so an
	# interrupt during startup cannot orphan the proxy or leak
	# the log file. (In bash an EXIT trap set in a function
	# remains in effect after the function returns.)
	trap "kill $mcp_pid 2>/dev/null; rm -f $mcp_log" EXIT INT TERM

	# Wait for URLs to appear in output (stop early if uvx died;
	# only the trailing /sse path segment is rewritten to /mcp,
	# so server names containing "sse" are preserved)
	mcp_urls=""
	for i in {1..30}; do
		mcp_urls=$(grep -o 'http://[^ ]*/servers/[^ ]*' "$mcp_log" 2>/dev/null | sed 's|/sse$|/mcp|' || true)
		[[ -n "$mcp_urls" ]] && break
		kill -0 $mcp_pid 2>/dev/null || break
		sleep 1
		echo "Loading... (waited $i second(s))"
	done

	if [[ -z "$mcp_urls" ]]; then
		echo -e "\nFailed to launch MCP servers. Exiting...\n" >&2
		if [[ -f "$mcp_log" ]]; then
			echo "--- mcp-proxy output ---" >&2
			cat "$mcp_log" >&2
			rm -f "$mcp_log"
		fi
		exit 1
	fi

	echo -e "\n\n\n"
	echo "Set the following MCP server urls inside llama-server webui:"
	printf "%s\n" "$mcp_urls"
	echo -e "\n\n\n"
}

while getopts ":hvdr:c:o:isp:ta:em" opt; do
	case "$opt" in
		h)
			echo "Usage: llm [-h | -v | -d | -r | -c | -o | -i | -s | -p | -t | -a | -e | -m] [model dir]"
			echo "    -h -> prints help"
			echo "    -v -> prints version"
			echo "    -d -> prints reference directory"
			echo "    -r [dir] -> temporarily set reference directory"
			echo "    -c [dir] -> prints the config (input an invalid dir for default)"
			echo "    -o [dir] -> override/add default config file to ref_dir/dir"
			echo "    -i -> enable mmproj (will continue if mmproj*.gguf not present)"
			echo "    -s -> enable MCP servers defined in ref_mcp"
			echo "    -p [port] -> change MCP proxy port"
			echo "    -t -> force enable thinking using info inside thinking.txt"
			echo "    -a [configs] -> append configs as parameters"
			echo "    -e -> use default llama-server settings instead of settings.json"
			echo "    -m -> start MCP servers without launching llama-server"

			echo ""

			echo "Models are directories inside $ref_dir"
			echo "    - Should contain a .gguf model file, config.txt, and (opt) mmproj*.gguf"

			echo ""

			echo "Available models:"
			if [[ -d "$ref_dir" ]]; then
				find "$ref_dir" -mindepth 1 -maxdepth 1 -type d ! -name "templates"
			else
				echo "(none - reference directory not found: $ref_dir)"
			fi
			exit 0
			;;
		v)
			echo "Copyright (c) 2026 brandonfglx and licensed under the MIT license"
			echo "llm (llama-server staging script) v1.0.0"
			echo -e "\nRunning llama-server version:"
			if ! command -v llama-server >/dev/null 2>&1; then
				echo "Error: llama-server not found in PATH" >&2
				exit 1
			fi
			llama-server --version
			exit 0
			;;
		d)
			echo "Current reference directory: $ref_dir"
			exit 0
			;;
		r)
			ref_dir="$OPTARG"
			;;
		c)
			if [[ -f "$ref_dir/$OPTARG/config.txt" ]]; then
				echo "Config for $OPTARG:"
				cat "$ref_dir/$OPTARG/config.txt"
			elif [[ -f "$ref_dir/default-config.txt" ]]; then
				echo "Default config:"
				cat "$ref_dir/default-config.txt"
			elif [[ -f "$ref_dir/default_config.txt" ]]; then
				echo "Default config:"
				cat "$ref_dir/default_config.txt"
			else
				echo "Error: No config.txt found for $OPTARG and no default config file found at $ref_dir/default-config.txt" >&2
				exit 1
			fi

			exit 0
			;;
		o)
			# The default file is default-config.txt (as used by
			# -c); default_config.txt is accepted as a fallback.
			default_cfg=""
			if [[ -f "$ref_dir/default-config.txt" ]]; then
				default_cfg="$ref_dir/default-config.txt"
			elif [[ -f "$ref_dir/default_config.txt" ]]; then
				default_cfg="$ref_dir/default_config.txt"
			else
				echo "Error: No default config file found at $ref_dir/default-config.txt" >&2
				exit 1
			fi

			if [[ -f "$ref_dir/$OPTARG/config.txt" ]]; then
				if ! confirm_yes "Confirm [y/N] override config.txt -> "; then
					echo -e "\nExecution aborted."
					exit 0
				fi
				echo ""
			fi

			mkdir -p "$ref_dir/$OPTARG"
			cat "$default_cfg" > "$ref_dir/$OPTARG/config.txt"
			echo "Successfully written config file: $default_cfg -> $ref_dir/$OPTARG/config.txt"
			exit 0
			;;
		i)
			mmproj="process"
			;;
		s)
			mcp_enabled=1
			;;
		p)
			mcp_port="$OPTARG"
			;;
		t)
			thinking_enabled=1
			;;
		a)
			add_configs="$OPTARG"
			;;
		e)
			settings=""
			;;
		m)
			skip_to_mcp=1
			;;
		\?)
			echo "Error: Invalid flag -> -$OPTARG" >&2
			exit 1
			;;
		:)
			echo "Error: Missing argument for flag -> -$OPTARG" >&2
			exit 1
			;;
	esac
done

if [[ $skip_to_mcp -ne 0 ]]; then
	load_mcp_configs

	if [[ -z "$mcp_fp" ]]; then
		echo "Error: Cannot find $ref_mcp in $ref_dir. Exiting without MCP servers..." >&2
		exit 1
	fi

	start_mcp_proxy

	echo "Now running until shutdown using ctrl+c..."
	wait
	exit 0
fi

shift $((OPTIND - 1))

model_dir="$1"
config=""

if [[ -z "$model_dir" ]]; then
	echo "Error: No model directory given (use '-h' for more info)" >&2
	exit 1
fi

if [[ ! -d "$ref_dir/$model_dir" ]]; then
	echo "Error: No model directory found at $ref_dir/$model_dir" >&2
	exit 1
fi

# get appropriate model file: first in sorted order (so split
# shards select 00001), ignoring mmproj/MTP/draft files, as a
# single scalar path (multiple matches must not be joined into
# one bogus -m argument)
model_file=$(find "$ref_dir/$model_dir" -maxdepth 1 -type f -iname "*.gguf" ! -iname "mmproj*" ! -iname "*mtp*" ! -iname "*dflash*" ! -iname "*draft*" -print | sort | head -n 1)
if [[ -z "$model_file" ]]; then
	echo "Error: No .gguf model file found in $ref_dir/$model_dir" >&2
	exit 1
fi

# use settings.json if available and enabled
if [[ -n "$settings" ]]; then
	if [[ -f "$ref_dir/$settings_fp" ]]; then
		settings_args=(--ui-config-file "$ref_dir/$settings_fp")
	else
		echo "Error: Cannot find $ref_dir/$settings_fp. Continuing with default settings..." >&2
	fi
else
	echo "INFO: Running with default llama-server settings."
fi

# apply config and replace ref vars
if [[ -f "$ref_dir/$model_dir/config.txt" ]]; then
	config=$(cat "$ref_dir/$model_dir/config.txt")

	# replace reference variables
	config="${config//ref_dir/$ref_dir}"
	config="${config//model_dir/$model_dir}"
else
	echo "Error: No config.txt file found in $ref_dir/$model_dir. Continuing without config..." >&2
	echo "Tip: Use '-c' to get config.txt format or '-o $model_dir' to write a default config.txt at directory" >&2
fi

# apply additional configs
if [[ -n "$add_configs" ]]; then
	# replace reference variables
	add_configs="${add_configs//ref_dir/$ref_dir}"
	add_configs="${add_configs//model_dir/$model_dir}"

	config="$config $add_configs"
fi

# enable mmproj
if [[ "$mmproj" == "process" ]]; then
	mmproj=$(find "$ref_dir/$model_dir" -maxdepth 1 -type f -iname "mmproj*.gguf" -print | sort | head -n 1)

	if [[ -z "$mmproj" ]]; then
		echo "Error: Cannot find mmproj*.gguf file in $ref_dir/$model_dir. Continuing without vision..." >&2
		mmproj="none"
	else
		mmproj_args=(--mmproj "$mmproj")
	fi
fi

# enable mcp servers and builtin configs
if [[ $mcp_enabled -ne 0 ]]; then
	load_mcp_configs

	if [[ -z "$mcp_fp" ]]; then
		echo "Error: Cannot find $ref_mcp in $ref_dir. Continuing without MCP servers..." >&2
	else
		config="${config} --webui-mcp-proxy"
	fi

	if [[ -z "$builtin_fp" ]]; then
		echo "Error: Cannot find $ref_builtin in $ref_dir. Continuing without builtin servers..." >&2
		builtin="none"
	else
		builtin=$(cat "$builtin_fp")
		config="${config} --tools $builtin"
	fi
fi

# enable thinking
if [[ $thinking_enabled -ne 0 ]]; then
	if [[ -f "$ref_dir/$thinking_file" ]]; then
		config="${config} $(cat "$ref_dir/$thinking_file")"
	else
		echo "Error: Cannot find $ref_dir/$thinking_file. Continuing without thinking..." >&2
	fi
fi

echo "Model file: $model_file"
echo "mmproj: $mmproj; mcp_enabled: $mcp_enabled; mcp_port: $mcp_port; builtin: $builtin"
echo ""

# print mcp config
if [[ -n "$mcp_fp" ]]; then
	echo "mcp config:"
	cat "$mcp_fp"
	echo ""
fi

echo "Config: $config"
echo ""
echo "Running: llama-server -m $model_file ${settings_args[*]} $config ${mmproj_args[*]}"

echo ""

# execute llama-server and mcp-proxy if specified
if confirm_yes "Confirm [y/N] -> "; then
	echo ""

	if [[ $mcp_enabled -ne 0 && -n "$mcp_fp" ]]; then
		start_mcp_proxy
	fi

	# Split $config into words (bash equivalent of zsh
	# ${(z)config}: quotes respected, no globbing). config.txt
	# is trusted local input, as with the zsh original.
	set -f
	config_parse=$(printf "%s" "$config" | tr '\n\r\t' '   ')
	if ! eval "set -- $config_parse"; then
		set +f
		echo "Error: Unable to parse config: $config" >&2
		exit 1
	fi
	set +f
	llama-server -m "$model_file" "${settings_args[@]}" "$@" "${mmproj_args[@]}"
else
	echo -e "\n\nExecution aborted."
fi
