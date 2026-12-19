#!/bin/bash

declare -r DOTNET_TARGET_WORKLOAD_VERSION="${1}"

declare -r ARTIFACTS_FOLDER_PATH="${2}"

declare -r SHOULD_RESTORE_WORKLOADS="${3:-true}"  # this is a boolean parameter that defaults to true

# the legacy 'brew install --cask objectivesharpie' (3.5.x) cannot parse the xcode 26 sdk headers so we use the dotnet-tool flavour of sharpie
declare -r SHARPIE_TOOL_VERSION="${SHARPIE_TOOL_VERSION:-27.3.0.74}"

if [ -z "${DOTNET_TARGET_WORKLOAD_VERSION}" ]; then
  echo "##vso[task.logissue type=error]Missing 'DOTNET_TARGET_WORKLOAD_VERSION' which was expected to be parameter #1."
  exit 1
fi

if [ -z "${ARTIFACTS_FOLDER_PATH}" ]; then
  echo "##vso[task.logissue type=error]Missing 'ARTIFACTS_FOLDER_PATH' which was expected to be parameter #2."
  exit 5
fi

# the android-gradle-plugin we use requires gradle 9.6+ to bootstrap the gradle-wrapper (which then pins gradle to the exact version we need)
# 'brew reinstall' alone would fail on agents that don't come with the unversioned 'gradle' formula preinstalled
if brew   list   --formula   gradle   >/dev/null 2>&1; then
  brew   upgrade   gradle
else
  brew   install   gradle
fi
#declare exitCode=$?
#if [ $exitCode != 0 ]; then  # intentionally disabled because the installation though successful returns a non-zero exit code for some reason and we need to figure out why
#  echo "##vso[task.logissue type=error]Failed to install 'gradle'."
#  exit 20
#fi

# in github ci gradle is installed under    /opt/homebrew/opt/gradle/bin
# (but in azure devops and on intel runners it is installed under   /usr/local/opt/gradle/bin)   so we let brew tell us where it is
declare gradleBinFolderpath="$(brew --prefix gradle)/bin"

if [[ ! -d "$gradleBinFolderpath" ]];then
  echo "##vso[task.logissue type=error]Gradle doesn't appear to have been installed under '$gradleBinFolderpath/' as expected - cannot proceed"
  exit 25
fi

echo "export PATH=\"$gradleBinFolderpath:\$PATH\"" >> /Users/runner/.zprofile
echo "export PATH=\"$gradleBinFolderpath:\$PATH\"" >> /Users/runner/.bash_profile
source /Users/runner/.bash_profile

brew  install  --cask   microsoft-openjdk@17  # brew   install   openjdk@17   this installs the temurin flavour of openjdk which is not that great  
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to install java through 'openjdk@17'."
  exit 30
fi

if [[ ! -d "/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home" ]];then
  echo "##vso[task.logissue type=error]Java doesn't appear to have been installed under '/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home' as expected - cannot proceed"
  exit 35
fi

echo 'export PATH="/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home/bin:$PATH"' >> /Users/runner/.zprofile
echo 'export JAVA_HOME="/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home"     ' >> /Users/runner/.zprofile

echo 'export PATH="/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home/bin:$PATH"' >> /Users/runner/.bash_profile
echo 'export JAVA_HOME="/Library/Java/JavaVirtualMachines/microsoft-17.jdk/Contents/Home"     ' >> /Users/runner/.bash_profile
source /Users/runner/.bash_profile

echo "** Path now is :"
echo
echo "$PATH"

# we enforce this via global.json
# curl -sSL "https://dot.net/v1/dotnet-install.sh" | bash /dev/stdin -Channel 10.0 -Version 10.0.404
# declare exitCode=$?
# if [ $exitCode != 0 ]; then
#   echo "##vso[task.logissue type=error]Failed to install 'dotnet10'."
#   exit 40
# fi

# dotnet10 on macos places its named-mutexes under $TMPDIR verbatim and if TMPDIR is set-but-empty it crashes with
#
#     System.IO.IOException: ... 'NuGet-Migrations' ... lstat("", ...) == -1; errno == ENOENT
#
# so we make sure TMPDIR is never empty for us and we give the 'sudo dotnet' calls their own root-owned dirs  (we dont
# want root to create root-owned .dotnet folders inside the TMPDIR of the runner-user because that would break the
# subsequent non-sudo dotnet calls)
echo
echo "** TMPDIR='${TMPDIR}' HOME='${HOME}'"
if [ -z "${TMPDIR}" ]; then
  export TMPDIR="/private/tmp/"
  echo "TMPDIR=${TMPDIR}" >> "${GITHUB_ENV:-/dev/null}"
  echo "** TMPDIR was empty - set it to '${TMPDIR}'"
fi

sudo    mkdir   -p   -m 700   "/var/root/.dotnet-tmp"
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to create the temp dir for 'sudo dotnet'."
  exit 45
fi

declare -a SUDO_DOTNET=(sudo  env  TMPDIR="/var/root/.dotnet-tmp/"  HOME="/var/root"  DOTNET_CLI_HOME="/var/root"  DOTNET_NOLOGO=1  DOTNET_CLI_TELEMETRY_OPTOUT=1  dotnet)

echo
echo "** Dotnet CLI:"
which    dotnet   &&   dotnet   --version   &&   "${SUDO_DOTNET[@]}"   --version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Something's wrong with 'dotnet' cli."
  exit 50
fi

echo
echo "** Installing sharpie (Sharpie.Bind.Tool ver. '${SHARPIE_TOOL_VERSION}') ..."
dotnet   tool   update   --global   Sharpie.Bind.Tool   --version "${SHARPIE_TOOL_VERSION}"
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to install 'Sharpie.Bind.Tool'."
  exit 55
fi

export PATH="${HOME}/.dotnet/tools:${PATH}"
echo "${HOME}/.dotnet/tools" >> "${GITHUB_PATH:-/dev/null}"

#
# we do our best to explicitly version-pin our workloads so as to preemptively avoid problems that
# would be bound to crop up sooner or later by blindly auto-upgrading to bleeding-edge workloads
# 
# also note that issuing a 'dotnet workload restore' doesnt work reliably and this is why resorted
# to being so explicit about the workloads we need 
#

if [ "${SHOULD_RESTORE_WORKLOADS}" != "true" ]; then
  echo "** Skipping dotnet workload restoration per 'SHOULD_RESTORE_WORKLOADS=${SHOULD_RESTORE_WORKLOADS}'!=true (meaning we had a happy cache-hit in this run)."

else

  echo "** Restoring dotnet-workloads ver. '${DOTNET_TARGET_WORKLOAD_VERSION}' because it seems we had a cache-miss in this run ..."
  "${SUDO_DOTNET[@]}"                                      \
               workload                                    \
               install                                     \
                   ios                                     \
                   android                                 \
                   maccatalyst                             \
                   maui                                    \
                   maui-ios                                \
                   maui-tizen                              \
                   maui-android                            \
                   maui-maccatalyst    --version "${DOTNET_TARGET_WORKLOAD_VERSION}"
  declare exitCode=$?
  if [ $exitCode != 0 ]; then
    echo "##vso[task.logissue type=error]Failed to restore dotnet workloads."
    exit 60
  fi
  
  cd "Laerdal.McuMgr.Bindings.iOS"
  declare exitCode=$?
  if [ $exitCode != 0 ]; then
    echo "##vso[task.logissue type=error]Failed to cd to Laerdal.McuMgr.Bindings.iOS"
    exit 65
  fi

  "${SUDO_DOTNET[@]}"                                      \
               workload                                    \
               restore  --version "${DOTNET_TARGET_WORKLOAD_VERSION}"
  declare exitCode=$?
  if [ $exitCode != 0 ]; then
    echo "##vso[task.logissue type=error]Failed to restore dotnet workloads."
    exit 70
  fi
  cd - || exit 71
fi

cd "Laerdal.McuMgr.Bindings.Android"
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to cd to Laerdal.McuMgr.Bindings.Android"
  exit 75
fi

"${SUDO_DOTNET[@]}"                                      \
             workload                                    \
             restore
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to restore dotnet workloads."
  exit 80
fi
cd - || exit 85

echo
echo    "--------------------------------------------------"
cat    Laerdal.McuMgr.Bindings.Android.Native/gradle.properties
echo    "--------------------------------------------------"

echo "** XCode Installations:"
ls  -ld  /Applications/Xcode* || exit 90

# this is vital in order to select ios 16.2+
#
# sudo   xcode-select   -s   /Applications/Xcode.app/Contents/Developer
# declare exitCode=$?
# if [ $exitCode != 0 ]; then
#   echo "##vso[task.logissue type=error]Failed to apply 'xcode-select'."
#   exit 90
# fi
# echo

echo
echo "** XCode SDKs:"
xcodebuild -showsdks
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to list XCode SDKs."
  exit 93
fi

echo "** Default-Java Location:"
which    java
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'java'."
  exit 100
fi

echo "** Java Version:"
java               -version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'java'."
  exit 105
fi

echo
echo "** Javac Version:"
javac             -version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'javac'."
  exit 110
fi

echo
echo "** Gradle Location and Version:"
which gradle    &&    gradle           --version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'gradle'."
  exit 120
fi


echo
echo "** Sharpie Version:"
sharpie         --version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'sharpie'."
  exit 130
fi

echo
echo "** XcodeBuild Version:"
xcodebuild   -version
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to find 'xcodebuild'."
  exit 140
fi


echo
echo "** Adding 'Artifacts' Folder as a Nuget Source (dotnet):"
mkdir -p "${ARTIFACTS_FOLDER_PATH}"   &&   dotnet   nuget   add   source   "${ARTIFACTS_FOLDER_PATH}"   --name "LocalArtifacts"
declare exitCode=$?
if [ $exitCode != 0 ]; then
  echo "##vso[task.logissue type=error]Failed to add 'Artifacts' folder as a nuget source."
  exit 170
fi

dotnet nuget list source
