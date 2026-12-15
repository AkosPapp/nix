#!/bin/bash

REPOS_ROOT="/root/repos"
FINAL_RESULT_ROOT="${REPOS_ROOT}/result"
SYSTEMS=("x86_64-linux" "aarch64-linux")

SYSTEMS_JSON="$(echo "${SYSTEMS[@]}" | tr " " ",")"

set -e

# Output: space-separated full target references.
generate_targets() {
    local flake_path="$1"
    
    nix eval --impure --raw --expr "
      let
        flake = builtins.getFlake \"${flake_path}\";
        systems = builtins.fromJSON \"[${systems_json}]\"; # From the shell environment

        getSystemTargets = attrName: builtins.concatMap (system:
          let
            attrSet = (flake.\${attrName}.\${system} or {});
            names = builtins.attrNames attrSet;
          in
            # Output format: '.#<attrName>.<system>.<name>'
            map (name: \"${flake_path}#\${attrName}.\${system}.\${name}\") names
        ) systems;

        # NixOS targets: Output format: '.#nixosConfigurations.<name>.config.system.build.toplevel'
        nixosConfigs = flake.nixosConfigurations or {};
        nixosNames = builtins.attrNames nixosConfigs;
        nixosTargets = map (name: \"${flake_path}#nixosConfigurations.\${name}.config.system.build.toplevel\") nixosNames;

      in
        builtins.concatStringsSep \" \" (
          nixosTargets ++ 
          (getSystemTargets \"packages\") ++ 
          (getSystemTargets \"devShells\")
        )
    " --argstr systems_json "${SYSTEMS_JSON}"
}

echo "Starting Nix Flake Repository Update and Build Process."
echo "--------------------------------------------------------"

while true; do
    find "${REPOS_ROOT}" -mindepth 2 -maxdepth 2 -type d \
      -not -path "${FINAL_RESULT_ROOT}/*" \
      -not -name ".*" | while read -r repo_path; do

        if [ ! -f "${repo_path}/flake.nix" ]; then
            echo "Skipping ${repo_path}: No flake.nix found."
            continue
        fi

        owner=$(basename "$(dirname "${repo_path}")")
        repo=$(basename "${repo_path}")
        owner_repo="${owner}/${repo}"

        echo -e "\n---> Processing: ${owner_repo} (Path: ${repo_path})"

        if [ ! -d "${repo_path}/.git" ]; then
            echo "-> WARNING: Not a git repository. Skipping pull, but will proceed with build."
            PULL_CHANGED="true" # Force build if not a git repo
        else
            cd "${repo_path}" || { echo "Failed to cd to ${repo_path}"; continue; }

            PULL_OUTPUT=$(git pull --ff-only 2>&1)
            PULL_STATUS=$?

            if [ ${PULL_STATUS} -ne 0 ]; then
                echo "-> Git pull failed (Status ${PULL_STATUS}). Skipping build."
                echo "${PULL_OUTPUT}"
                continue
            fi

            if echo "${PULL_OUTPUT}" | grep -q 'Fast-forward\|Updating'; then
                PULL_CHANGED="true"
                echo "-> Changes detected via Fast-forward. Starting build."
            else
                PULL_CHANGED="false"
                echo "-> No changes detected or already up-to-date. Skipping build."
            fi
        fi

        if [ "${PULL_CHANGED}" == "true" ]; then

            TARGETS_LIST=$(generate_targets "${repo_path}")

            REPO_RESULT_DIR="${FINAL_RESULT_ROOT}/${owner}/${repo}"
            rm -rf "${REPO_RESULT_DIR}"
            mkdir -p "${REPO_RESULT_DIR}"

            for target_ref in ${TARGETS_LIST}; do

                out_name=""
                if [[ "$target_ref" == *".nixosConfigurations."* ]]; then
                    # Example: .#nixosConfigurations.host1.config.system.build.toplevel -> nixosConfigs/host1
                    # The output link is simplified here to match the NixOS config name
                    out_name=$(echo "$target_ref" | sed -E "s/.*nixosConfigurations\.([^\.]+)\.config.*/nixosConfigs\/\1/")
                else
                    # Example: .#packages.x86_64-linux.hello -> x86_64-linux/packages/hello
                    # Example: .#devShells.aarch64-linux.default -> aarch64-linux/devShells/default
                    out_name=$(echo "$target_ref" | sed -E "s/\.#([^\.]+)\.([^\.]+)\.([^\.]+)/\2\/\1\/\3/")
                fi

                out_link_path="${REPO_RESULT_DIR}/$(cut -d'#' -f2- <<< "${out_name}")"

                echo "   -> Building ${target_ref} (Link: ${out_link_path})"

                nix build --no-warn-dirty --out-link "${out_link_path}" "${target_ref}" \
                    || echo "   !!! WARNING: Build failed for ${target_ref} in ${owner_repo}. Check logs."

            done

            echo "-> Build process complete for ${owner_repo}."
        fi

    done
    sleep 60
done