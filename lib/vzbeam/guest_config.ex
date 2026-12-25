defmodule VzBeam.GuestConfig do
  @moduledoc "The config file behind `new --config` and `provision`: parsed and checked here, once."
  alias VzBeam.{Defaults, GuestPolicy}

  defmodule User do
    @moduledoc false
    # Keeps the password out of crash reports and `inspect` output.
    @derive {Inspect, except: [:password]}
    @enforce_keys [:name, :full_name, :password, :auto_login]
    defstruct @enforce_keys
  end

  @enforce_keys [:image, :cpu, :mem_gb, :disk_gb, :user, :setup]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @keys ~w(image cpu memGb diskGb user setup)
  @user_keys ~w(name fullName password autoLogin)

  @spec load(Path.t()) :: {:ok, t} | {:error, String.t()}
  def load(path) do
    path = Path.expand(path)
    dir = Path.dirname(path)
    defaults = Defaults.values()

    with {:ok, map} <- read(path),
         :ok <- known(map, @keys, ""),
         {:ok, image} <- field(map, "", "image", :required, :string),
         {:ok, cpu} <- field(map, "", "cpu", defaults.cpu, :positive),
         {:ok, mem_gb} <- field(map, "", "memGb", defaults.mem_gb, :positive),
         {:ok, disk_gb} <- field(map, "", "diskGb", defaults.disk_gb, :positive),
         {:ok, user} <- user(map),
         {:ok, setup} <- field(map, "", "setup", nil, :string),
         {:ok, setup} <- resolve_setup(setup, dir) do
      {:ok,
       %__MODULE__{
         image: resolve_image(image, dir),
         cpu: cpu,
         mem_gb: mem_gb,
         disk_gb: disk_gb,
         user: user,
         setup: setup
       }}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{} = map} -> {:ok, map}
          {:ok, _} -> {:error, "#{path} must hold a JSON object"}
          # The decode error quotes the file, password included, so it is not passed on.
          {:error, %{position: at}} -> {:error, "#{path} is not valid JSON (byte #{at})"}
        end

      {:error, reason} ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp user(map) do
    with {:ok, user} <- field(map, "", "user", %{}, :object),
         :ok <- known(user, @user_keys, "user."),
         {:ok, password} <- field(user, "user.", "password", :required, :password),
         {:ok, name} <-
           field(user, "user.", "name", Defaults.values().ssh_user, :user_name),
         {:ok, full_name} <- field(user, "user.", "fullName", name, :string),
         {:ok, auto_login} <- field(user, "user.", "autoLogin", true, :boolean) do
      {:ok, %User{name: name, full_name: full_name, password: password, auto_login: auto_login}}
    end
  end

  defp known(map, keys, prefix) do
    case Enum.sort(Map.keys(map) -- keys) do
      [] -> :ok
      [key | _] -> {:error, "unknown key `#{prefix}#{key}`"}
    end
  end

  defp field(map, prefix, key, default, kind) do
    case Map.fetch(map, key) do
      :error when default == :required ->
        {:error, "missing `#{prefix}#{key}`"}

      :error ->
        {:ok, default}

      {:ok, value} ->
        if valid?(kind, value),
          do: {:ok, value},
          else: {:error, "`#{prefix}#{key}` must be #{expected(kind)}"}
    end
  end

  defp valid?(:string, v), do: is_binary(v) and v != ""
  defp valid?(:positive, v), do: is_integer(v) and v > 0
  defp valid?(:boolean, v), do: is_boolean(v)
  defp valid?(:object, v), do: is_map(v)
  defp valid?(:user_name, v), do: is_binary(v) and GuestPolicy.valid_ssh_user?(v)

  # A control character would cut the password short where it is sent as one line.
  # macOS's own account rules are asked for separately, through the sidecar.
  defp valid?(:password, v), do: is_binary(v) and not (v =~ ~r/[\x00-\x1f\x7f]/)

  defp expected(:string), do: "a non-empty string"
  defp expected(:positive), do: "a positive integer"
  defp expected(:boolean), do: "true or false"
  defp expected(:object), do: "an object"

  defp expected(:user_name),
    do: "a short user name (lowercase letters, digits, `_` or `-`; not root)"

  defp expected(:password), do: "a string without control characters"

  defp resolve_setup(nil, _dir), do: {:ok, nil}

  defp resolve_setup(setup, dir) do
    path = Path.expand(setup, dir)

    if File.regular?(path),
      do: {:ok, path},
      else: {:error, "`setup` is not a regular file: #{path}"}
  end

  defp resolve_image(image, dir) do
    local = Path.expand(image, dir)

    if image != "latest" and URI.parse(image).scheme == nil and Path.type(image) == :relative and
         File.regular?(local),
       do: local,
       else: image
  end
end
