#!/usr/bin/env bash
#
# This file is part of REANA.
# Copyright (C) 2026 CERN.
#
# REANA is free software; you can redistribute it and/or modify it
# under the terms of the MIT License; see LICENSE file for more details.

set -o errexit
set -o nounset

# Output helpers shared by all REANA shell scripts; keep them identical.
# shellcheck disable=SC2329
{
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then STDOUT_COLOUR=true; else STDOUT_COLOUR=false; fi
    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then STDERR_COLOUR=true; else STDERR_COLOUR=false; fi

    print_arrow() {
        if [ "$STDOUT_COLOUR" = true ]; then
            printf '\033[%s;1m==>\033[0m \033[1m%s\033[0m\n' "$1" "$2"
        else
            printf '==> %s\n' "$2"
        fi
    }

    print_label() {
        if [ "$STDERR_COLOUR" = true ]; then
            printf '\033[%s;1m%s:\033[0m %s\n' "$1" "$2" "$3" >&2
        else
            printf '%s: %s\n' "$2" "$3" >&2
        fi
    }

    print_heading() { print_arrow 34 "$*"; }
    print_command() { print_arrow 32 "$*"; }
    print_success() { printf '%s\n' "$*"; }
    print_warning() { print_label 33 Warning "$*"; }
    print_error() { print_label 31 Error "$*"; }

    format_command() {
        local arg display="" quote="'" escaped="'\\''"
        for arg in "$@"; do
            case $arg in
            "{}") ;;
            "" | *[!A-Za-z0-9_./=:,+@%-]*)
                arg="'${arg//$quote/$escaped}'"
                ;;
            esac
            display="$display $arg"
        done
        printf '%s' "${display# }"
    }

    # Not for shell functions (set -e does not apply inside them) or captured
    # output (announce such commands with print_command instead).
    run_cmd() {
        local display status=0
        display=$(format_command "$@")
        print_command "$display"
        "$@" || status=$?
        if [ "$status" -ne 0 ]; then
            print_error "Command \`$display\` exited with status $status."
        fi
        return "$status"
    }
}

BINARY_NAME=reana-datastore-s3fs
GO_PACKAGES=(./cmd/... ./internal/...)
VERSION=${VERSION:-$(git describe --tags --always --dirty 2>/dev/null || echo "dev")}
LDFLAGS="-s -w -X github.com/reanahub/reana-datastore-s3fs/internal/version.Version=${VERSION}"

docker_build() {
    print_heading "Building Docker image"
    run_cmd docker build -t docker.io/reanahub/reana-datastore-s3fs .
}

docker_test() {
    print_heading "Testing Docker image"
    run_cmd docker run -i --rm docker.io/reanahub/reana-datastore-s3fs --version
}

format_go() {
    print_heading "Checking Go formatting"
    print_command "go fmt ${GO_PACKAGES[*]}"
    formatted=$(go fmt "${GO_PACKAGES[@]}")
    run_cmd go mod tidy
    if [[ -n "$formatted" ]]; then
        print_error "Go source files were not properly formatted. Run \`./run-tests.sh --format-go\` locally."
        echo "$formatted" >&2
        exit 1
    fi
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet -- go.mod go.sum; then
        print_error "Go module files were not properly formatted. Run \`./run-tests.sh --format-go\` locally."
        git diff -- go.mod go.sum >&2
        exit 1
    fi
}

format_prettier() {
    print_heading "Checking formatting of Markdown and other files"
    run_cmd prettier -c .
}

format_shfmt() {
    print_heading "Checking shell script formatting"
    run_cmd shfmt -d .
}

go_build() {
    print_heading "Building Go executable"
    run_cmd env CGO_ENABLED=0 go build \
        -trimpath \
        -ldflags "$LDFLAGS" \
        -o "$BINARY_NAME" \
        ./cmd/reana-datastore-s3fs
}

go_build_all() {
    print_heading "Building Linux amd64 and arm64 executables"
    run_cmd mkdir -p dist
    run_cmd env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build \
        -trimpath \
        -ldflags "$LDFLAGS" \
        -o "dist/${BINARY_NAME}-linux-amd64" \
        ./cmd/reana-datastore-s3fs
    run_cmd env CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build \
        -trimpath \
        -ldflags "$LDFLAGS" \
        -o "dist/${BINARY_NAME}-linux-arm64" \
        ./cmd/reana-datastore-s3fs
}

go_tests() {
    print_heading "Running Go tests"
    run_cmd go test -coverprofile coverage.txt "${GO_PACKAGES[@]}"
}

lint_commitlint() {
    print_heading "Linting commit messages"
    from=${2:-master}
    to=${3:-HEAD}
    pr=${4:-[0-9]+}
    if [ -n "${4:-}" ]; then
        pr_missing="Headline does not end with '(#$4)'"
    else
        pr_missing="Headline does not end with a PR number"
    fi
    if command -v commitlint >/dev/null 2>&1; then
        run_cmd commitlint --from="$from" --to="$to"
    else
        run_cmd npx commitlint --from="$from" --to="$to"
    fi
    print_heading "Checking PR numbers and merge commits in $from..$to"
    found=0
    while IFS= read -r line; do
        commit_hash=$(echo "$line" | cut -d ' ' -f 1)
        commit_title=$(echo "$line" | cut -d ' ' -f 2-)
        commit_number_of_parents=$(git rev-list --parents "$commit_hash" -n1 | awk '{print NF-1}')
        # (i) skip checking release commits generated by Release Please
        if [ "$commit_number_of_parents" -le 1 ] && echo "$commit_title" | grep -qE "^chore\(.*\): release"; then
            continue
        fi
        # (ii) check presence of PR number
        if ! echo "$commit_title" | grep -qE "\(#$pr\)$"; then
            print_error "$pr_missing: $commit_title"
            found=1
        fi
        # (iii) check absence of merge commits in feature branches
        if [ "$commit_number_of_parents" -gt 1 ]; then
            if echo "$commit_title" | grep -qE "^chore\(.*\): merge "; then
                break # skip checking maint-to-master merge commits
            else
                print_error "Merge commits are not allowed in feature branches: $commit_title"
                found=1
            fi
        fi
    done < <(git log "$from..$to" --format="%H %s")
    if [ $found -gt 0 ]; then
        exit 1
    fi
}

lint_goaudit() {
    print_heading "Linting Go code"
    run_cmd go install honnef.co/go/tools/cmd/staticcheck@latest
    run_cmd go install golang.org/x/vuln/cmd/govulncheck@latest
    run_cmd go mod verify
    run_cmd go vet "${GO_PACKAGES[@]}"
    run_cmd staticcheck "${GO_PACKAGES[@]}"
    run_cmd govulncheck "${GO_PACKAGES[@]}"
}

lint_hadolint() {
    print_heading "Linting Dockerfiles"
    print_command "docker run -i --rm docker.io/hadolint/hadolint:v2.12.0 <Dockerfile"
    docker run -i --rm docker.io/hadolint/hadolint:v2.12.0 <Dockerfile
}

lint_jsonlint() {
    print_heading "Linting JSON files"
    run_cmd find . -name "*.json" -exec jsonlint -q {} \+
}

lint_markdownlint() {
    print_heading "Linting Markdown files"
    run_cmd markdownlint-cli2 "**/*.md"
}

lint_shellcheck() {
    print_heading "Linting shell scripts"
    run_cmd find . -name "*.sh" -exec shellcheck {} \+
}

lint_yamllint() {
    print_heading "Linting YAML files"
    run_cmd yamllint .
}

all() {
    docker_build
    docker_test
    format_go
    format_prettier
    format_shfmt
    go_build
    go_build_all
    go_tests
    lint_commitlint
    lint_goaudit
    lint_hadolint
    lint_jsonlint
    lint_markdownlint
    lint_shellcheck
    lint_yamllint
    print_success "All checks passed."
}

help() {
    echo "Usage: $0 [options]"
    echo "Run the given checks in order; use --all alone and --lint-commitlint last."
    echo "Options:"
    echo "  --all                Perform all checks [default]"
    echo "  --docker-build       Check Docker build"
    echo "  --docker-test        Check Docker test"
    echo "  --format-go          Check formatting of Go code"
    echo "  --format-prettier    Check formatting of Markdown etc files"
    echo "  --format-shfmt       Check formatting of shell scripts"
    echo "  --go-build           Build Go executable"
    echo "  --go-build-all       Build Linux amd64 and arm64 executables"
    echo "  --go-tests           Check Go test suite"
    echo "  --help               Display this help message"
    echo "  --lint-commitlint    Check linting of commit messages"
    echo "  --lint-goaudit       Check linting of Go code"
    echo "  --lint-hadolint      Check linting of Dockerfiles"
    echo "  --lint-jsonlint      Check linting of JSON files"
    echo "  --lint-markdownlint  Check linting of Markdown files"
    echo "  --lint-shellcheck    Check linting of shell scripts"
    echo "  --lint-yamllint      Check linting of YAML files"
}

if [ $# -eq 0 ] || [ "$*" = --all ]; then
    all
    exit 0
fi

while [ $# -gt 0 ]; do
    case $1 in
    --help)
        help
        exit 0
        ;;
    --docker-build) docker_build ;;
    --docker-test) docker_test ;;
    --format-go) format_go ;;
    --format-prettier) format_prettier ;;
    --format-shfmt) format_shfmt ;;
    --go-build) go_build ;;
    --go-build-all) go_build_all ;;
    --go-tests) go_tests ;;
    --lint-commitlint)
        # Takes the remaining arguments: FROM, TO and PR number.
        if [ $# -gt 4 ] || [[ ${2-} == --* || ${3-} == --* || ${4-} == --* ]]; then
            print_error "Use --lint-commitlint last, followed only by FROM, TO and PR."
            exit 1
        fi
        lint_commitlint "$@"
        break
        ;;
    --lint-goaudit) lint_goaudit ;;
    --lint-hadolint) lint_hadolint ;;
    --lint-jsonlint) lint_jsonlint ;;
    --lint-markdownlint) lint_markdownlint ;;
    --lint-shellcheck) lint_shellcheck ;;
    --lint-yamllint) lint_yamllint ;;
    *)
        print_error "Invalid argument '$1'."
        help >&2
        exit 1
        ;;
    esac
    shift
done
print_success "All checks passed."
