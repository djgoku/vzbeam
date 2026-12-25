defmodule VzBeam.GuestConfigTest do
  use ExUnit.Case, async: true
  alias VzBeam.GuestConfig

  @minimal %{"image" => "latest", "user" => %{"password" => "hunter22"}}

  setup do
    dir = Path.join(System.tmp_dir!(), "vzbeam-config-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp load(dir, content) do
    path = Path.join(dir, "base.json")
    body = if is_binary(content), do: content, else: Jason.encode!(content)
    File.write!(path, body)
    GuestConfig.load(path)
  end

  test "only image and user.password are required", %{dir: dir} do
    assert {:ok, config} = load(dir, @minimal)
    assert %{image: "latest", cpu: 4, mem_gb: 8, disk_gb: 64, setup: nil} = config
    assert %{name: "admin", full_name: "admin", auto_login: true} = config.user
    assert config.user.password == "hunter22"
  end

  test "every key is honoured, with setup and a local image next to the file", %{dir: dir} do
    File.write!(Path.join(dir, "setup.sh"), "#!/bin/sh\n")
    File.write!(Path.join(dir, "local.ipsw"), "ipsw")

    assert {:ok, config} =
             load(dir, %{
               "image" => "local.ipsw",
               "cpu" => 8,
               "memGb" => 16,
               "diskGb" => 100,
               "user" => %{
                 "name" => "ci",
                 "fullName" => "CI User",
                 "password" => "hunter22",
                 "autoLogin" => false
               },
               "setup" => "setup.sh"
             })

    assert %{cpu: 8, mem_gb: 16, disk_gb: 100} = config
    assert %{name: "ci", full_name: "CI User", auto_login: false} = config.user
    assert config.image == Path.join(dir, "local.ipsw")
    assert config.setup == Path.join(dir, "setup.sh")
  end

  test "an image that is not a file next to the config passes through", %{dir: dir} do
    File.write!(Path.join(dir, "latest"), "not an image")

    for spec <- ["latest", "26A5368g", "https://h/x.ipsw", "/abs/x.ipsw", "missing.ipsw"] do
      assert {:ok, %{image: ^spec}} = load(dir, %{@minimal | "image" => spec})
    end
  end

  test "errors name the offending key", %{dir: dir} do
    user = @minimal["user"]

    cases = [
      {Map.delete(@minimal, "image"), "missing `image`"},
      {Map.delete(@minimal, "user"), "missing `user.password`"},
      {%{@minimal | "user" => %{}}, "missing `user.password`"},
      {Map.put(@minimal, "memGB", 8), "unknown key `memGB`"},
      {%{@minimal | "user" => Map.put(user, "shell", "zsh")}, "unknown key `user.shell`"},
      {Map.put(@minimal, "cpu", "8"), "`cpu` must be a positive integer"},
      {Map.put(@minimal, "diskGb", 0), "`diskGb` must be a positive integer"},
      {Map.put(@minimal, "memGb", nil), "`memGb` must be"},
      {%{@minimal | "image" => 27}, "`image` must be"},
      {%{@minimal | "user" => "admin"}, "`user` must be an object"},
      {%{@minimal | "user" => Map.put(user, "name", "root")}, "`user.name` must be"},
      {%{@minimal | "user" => Map.put(user, "name", "Bad Name")}, "`user.name` must be"},
      {%{@minimal | "user" => Map.put(user, "fullName", "")}, "`user.fullName` must be"},
      {%{@minimal | "user" => Map.put(user, "autoLogin", "yes")}, "`user.autoLogin` must be"},
      {%{@minimal | "user" => %{"password" => "ab\ncdef"}}, "`user.password` must be"},
      {Map.put(@minimal, "setup", "nope.sh"), "`setup` is not a regular file"},
      {Map.put(@minimal, "setup", "."), "`setup` is not a regular file"},
      {[1], "must hold a JSON object"}
    ]

    for {content, expected} <- cases do
      assert {:error, message} = load(dir, content)
      assert message =~ expected
    end

    assert {:error, message} = GuestConfig.load(Path.join(dir, "absent.json"))
    assert message =~ "cannot read"
  end

  test "neither errors nor inspect show the password", %{dir: dir} do
    assert {:error, message} = load(dir, ~s({"user": {"password": "s3cret-pw"}, oops}))
    assert message =~ "not valid JSON"
    refute message =~ "s3cret-pw"

    assert {:ok, config} = load(dir, %{@minimal | "user" => %{"password" => "s3cret-pw"}})
    refute inspect(config) =~ "s3cret-pw"
  end
end
