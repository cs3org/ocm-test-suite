# Capped docker compose and inspect helpers for the Reva registry gate.
# Stderr is dropped. Each external call is capped at 5 seconds.

use ./records.nu [is-record]

def is-list [value: any] {
    let kind = ($value | describe)
    ($kind | str starts-with "list") or ($kind | str starts-with "table")
}

def as-int [value: any] {
    if $value == null {
        return null
    }
    if (($value | describe) == "int") {
        return $value
    }
    try { $value | into int } catch { null }
}

def run-capped-job [bin: string, rest: list<string>] {
    let out_path = (^mktemp | str trim)
    let id = (job spawn {
        let result = (try {
            ^($bin) ...$rest | complete
        } catch {
            {exit_code: 127, stdout: ""}
        })
        {exit_code: $result.exit_code, stdout: $result.stdout}
        | to json
        | save --force $out_path
    })
    let deadline = ((date now) + 5sec)
    loop {
        let alive = (not (job list | where {|row| $row.id == $id} | is-empty))
        if not $alive {
            break
        }
        if (date now) >= $deadline {
            try { job kill $id } catch {}
            try { rm -f $out_path } catch {}
            return {exit_code: 124, stdout: ""}
        }
        sleep 100ms
    }
    let raw = (try { open --raw $out_path } catch { "" })
    try { rm -f $out_path } catch {}
    let parsed = (try { $raw | from json } catch { null })
    if not (is-record $parsed) {
        return {exit_code: 1, stdout: ""}
    }
    {
        exit_code: (as-int ($parsed.exit_code? | default 1) | default 1),
        stdout: ($parsed.stdout? | default ""),
    }
}

# Cap one external command at 5 seconds. Stderr is dropped so it cannot leak.
export def run-capped [argv: list<string>] {
    if ($argv | is-empty) {
        return {exit_code: 127, stdout: ""}
    }
    let bin = ($argv | first)
    let rest = ($argv | skip 1)
    if not (which timeout | is-empty) {
        let timed = (try {
            ^timeout --signal=KILL 5s $bin ...$rest | complete
        } catch {
            {exit_code: 127, stdout: ""}
        })
        if ($timed.exit_code == 124) or ($timed.exit_code == 137) {
            return {exit_code: 124, stdout: ""}
        }
        return {exit_code: $timed.exit_code, stdout: $timed.stdout}
    }
    run-capped-job $bin $rest
}

export def compose-tail [ctx: record, files: list<string>] {
    let project = ($ctx.stack_id? | default "" | str trim)
    if ($project | is-empty) or ($files | is-empty) {
        return null
    }
    let env_file = ($ctx.env_file? | default "")
    let env_args = if ($env_file | is-empty) { [] } else { ["--env-file" $env_file] }
    let f_args = ($files | each {|f| ["-f" $f]} | flatten)
    $env_args | append $f_args | append ["-p" $project]
}

# Only fixed operation names and role names go to the console. Never log argv or output.
def read-docker [op: string, roles: list<string>, argv: list<string>, decode: closure] {
    let start = (date now)
    let run = (run-capped $argv)
    let elapsed = (((date now) - $start) // 1ms)
    let code = $run.exit_code
    let value = if $code == 0 {
        try { do $decode $run.stdout } catch { null }
    }
    if $value == null {
        let names = ([sender receiver] | where {|role| $role in $roles} | str join ",")
        let kind = match $code { 0 => "parse ", 124 => "timeout ", _ => "" }
        print --stderr $"registry ($op) roles=($names) ($kind)exit=($code) elapsed_ms=($elapsed)"
    }
    $value
}

def parse-json-rows [text: string] {
    let rows = try { $text | from json --strict } catch { $text | from json --strict --objects }
    if (is-record $rows) {
        return [$rows]
    }
    if (is-list $rows) and ($rows | is-not-empty) and ($rows | all {|row| is-record $row}) {
        return $rows
    }
    null
}

def ps-service [row: record] {
    let from_field = ($row.Service? | default ($row.service? | default ""))
    $from_field | into string
}

def ps-id [row: record] {
    let from_field = ($row.ID? | default ($row.Id? | default ($row.id? | default "")))
    $from_field | str replace --regex '^sha256:' ''
}

export def compose-ps [compose: list<string>, roles: list<string>] {
    let argv = ($compose | append ["ps" "-a" "--format" "json"])
    read-docker "compose-ps" $roles $argv {|text|
        let rows = (parse-json-rows $text | each {|row|
            {service: (ps-service $row), id: (ps-id $row)}
        })
        if ($rows | is-not-empty) and ($rows | all {|row|
            ($row.service | is-not-empty) and ($row.id =~ '^[0-9a-fA-F]{12,64}$')
        }) {
            $rows
        }
    }
}

export def normalize-image-id [raw: string] {
    let text = ($raw | str trim)
    if ($text | str starts-with "sha256:") {
        $text | str substring 7..
    } else {
        $text
    }
}

# Execution network key is the compose project label. Compose publishes
# ocm-net under that name. Older stacks used ocm-net or a *_ocm-net key.
def container-ip [insp: record, project: string] {
    let nets = ($insp.NetworkSettings?.Networks? | default null)
    if not (is-record $nets) {
        return ""
    }
    let rows = ($nets | transpose name net)
    let by_project = ($rows | where {|row| $row.name == $project})
    let chosen = if not ($by_project | is-empty) {
        $by_project
    } else {
        $rows | where {|row|
            (($row.name == "ocm-net") or ($row.name | str ends-with "_ocm-net"))
        }
    }
    if ($chosen | is-empty) {
        return ""
    }
    let net = ($chosen | first | get net)
    if not (is-record $net) {
        return ""
    }
    let raw = ($net | get --optional IPAddress | default "")
    if $raw == null {
        return ""
    }
    $raw | into string | str trim
}

def slim-inspect [insp: record] {
    let labels = $insp.Config.Labels
    let project = $labels."com.docker.compose.project"
    let restarts = if "RestartCount" in $insp { $insp.RestartCount } else { $insp.State?.RestartCount? }
    {
        id: ($insp.Id | str replace --regex '^sha256:' ''),
        service: $labels."com.docker.compose.service",
        project: $project,
        status: ($insp.State?.Status? | default "" | into string),
        health: ($insp.State?.Health?.Status? | default "" | into string),
        restarts: $restarts,
        hostname: ($insp.Config?.Hostname? | default "" | into string),
        image_id: ($insp.Image? | default "" | into string),
        ip: (container-ip $insp $project),
    }
}

export def inspect-ids [ids: list<string>, roles: list<string>, project: string] {
    if ($ids | is-empty) {
        return []
    }
    let argv = (["docker" "inspect"] | append $ids)
    read-docker "inspect" $roles $argv {|text|
        let rows = (parse-json-rows $text | each {|row| slim-inspect $row})
        if (($rows | length) == ($ids | length)) and ($rows | all {|row|
            let valid = ($row.id =~ '^[0-9a-fA-F]{64}$') and ($row.project == $project)
            $valid and (($row.restarts | describe) == "int") and ($row.restarts >= 0)
        }) {
            $rows
        }
    }
}

export def find-slim [rows: list, ps: record] {
    # Compose may shorten IDs. Inspection must return a unique full ID for this service.
    let hit = ($rows | where {|row| $row.id | str starts-with $ps.id})
    if (($hit | length) == 1) and ($hit.0.service == $ps.service) { $hit.0 } else { null }
}

export def compose-services [compose: list<string>, roles: list<string>] {
    let argv = ($compose | append ["config" "--format" "json"])
    read-docker "compose-config" $roles $argv {|text|
        let cfg = ($text | from json --strict)
        if (is-record $cfg.services?) { $cfg.services }
    }
}

export def intended-image-ref [specs: record, services: list<string>] {
    let images = ($services | each {|name|
        let spec = ($specs | get --optional $name)
        if not (is-record $spec) {
            ""
        } else {
            let image = ($spec.image? | default ($spec.Image? | default ""))
            $image | into string | str trim
        }
    })
    if ($images | any {|image| $image | is-empty}) {
        return ""
    }
    let uniq = ($images | uniq)
    if ($uniq | length) != 1 {
        return ""
    }
    $uniq | first
}

export def resolved-image-id [image_ref: string, roles: list<string>] {
    if ($image_ref | is-empty) {
        return ""
    }
    let argv = ["docker" "image" "inspect" "--format" "{{.Id}}" $image_ref]
    read-docker "image-inspect" $roles $argv {|text|
        let id = ($text | str trim)
        if $id =~ '^(sha256:)?[0-9a-fA-F]{64}$' { $id }
    }
    | default ""
}
