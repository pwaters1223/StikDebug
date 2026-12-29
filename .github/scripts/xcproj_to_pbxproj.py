#!/usr/bin/env python3
"""Write project.pbxproj from project.xcproj, so Xcode 26 can open the project.

Only handles what StikDebug's project uses: synchronized folders, one app, one
embedded extension, and Swift packages. It stops if it meets anything else.

Usage: xcproj_to_pbxproj.py StikDebug.xcodeproj
"""
import hashlib
import json
import re
import sys
from pathlib import Path

bundle = Path(sys.argv[1])
text = (bundle / "project.xcproj").read_text(encoding="utf-8")
project = json.loads(re.sub(r",(\s*[}\]])", r"\1", text))
objects = {}


def uid(*parts):
    return hashlib.sha256("/".join(parts).encode()).hexdigest()[:24].upper()


def add(key, isa, **fields):
    assert key not in objects, key
    objects[key] = {"isa": isa, **fields}
    return key


def settings_for(settings, config):
    """Turn NAME[config=Debug] into plain NAME for that configuration only."""
    common, own = {}, {}
    for name, value in settings.items():
        match = re.fullmatch(r"(.+)\[config=(\w+)\]", name)
        if not match:
            common[name] = value
        elif match.group(2) == config:
            own[match.group(1)] = value
    return {**common, **own}


def config_list(owner, settings):
    ids = [add(uid(owner, "config", c), "XCBuildConfiguration", name=c,
               buildSettings=settings_for(settings, c)) for c in project["configurations"]]
    return add(uid(owner, "configs"), "XCConfigurationList", buildConfigurations=ids,
               defaultConfigurationIsVisible="0",
               defaultConfigurationName=project["default-configuration"])


root = uid("project")
targets = {t["name"]: t for t in project["targets"]}
products, folders, frameworks, main_children = {}, {}, [], []
extra_files = {}  # (folder, target) -> files a second target also compiles

for entry in project["files"]:
    if entry.get("kind") == "folder":
        folders[entry["path"]] = entry
    elif entry.get("kind") == "group" and entry["name"] == "Products":
        for item in entry["children"]:
            name = item["path"].replace("<PRODUCTS>/", "")
            products[name] = item
            add(item["id"], "PBXFileReference", explicitFileType=item["type"],
                includeInIndex="0", path=name, sourceTree="BUILT_PRODUCTS_DIR")
    elif entry.get("kind") == "group" and entry["name"] == "Frameworks":
        for item in entry["children"]:
            path = item["path"].replace("<SDK>/", "")
            frameworks.append(add(uid("framework", path), "PBXFileReference",
                                  lastKnownFileType="wrapper.framework",
                                  name=path.rsplit("/", 1)[-1], path=path, sourceTree="SDKROOT"))
    elif "kind" not in entry:
        folder, _, rest = entry["path"].partition("/")
        for member in entry["target-membership"]:
            target = member.split("/")[0]
            if target != folder:  # its own folder already includes it
                extra_files.setdefault((folder, target), []).append(rest)
    else:
        sys.exit(f"Unexpected entry: {entry}")

for path, entry in folders.items():
    exceptions = [(e["target"], e["exclusions"]) for e in entry.get("membership-exceptions", [])]
    exceptions += [(t, files) for (folder, t), files in extra_files.items() if folder == path]
    ids = [add(uid("exceptions", path, t), "PBXFileSystemSynchronizedBuildFileExceptionSet",
               membershipExceptions=files, target=targets[t]["id"]) for t, files in exceptions]
    main_children.append(add(uid("folder", path), "PBXFileSystemSynchronizedRootGroup",
                             exceptions=ids, path=path, sourceTree="<group>"))

main_children.append(add(uid("group", "Frameworks"), "PBXGroup", children=frameworks,
                         name="Frameworks", sourceTree="<group>"))
products_group = add(uid("group", "Products"), "PBXGroup",
                     children=[p["id"] for p in products.values()],
                     name="Products", sourceTree="<group>")
main_children.append(products_group)
main_group = add(uid("group", "main"), "PBXGroup", children=main_children, sourceTree="<group>")

packages = {}
for package in project["packages"]:
    url = package["repository"]
    packages[url.rsplit("/", 1)[-1]] = add(
        uid("package", url), "XCRemoteSwiftPackageReference", repositoryURL=url,
        requirement={"kind": "upToNextMajorVersion",
                     "minimumVersion": package["version"]["up-to-next-major-version"]})

PHASES = {"compile-sources": "PBXSourcesBuildPhase", "frameworks": "PBXFrameworksBuildPhase",
          "resources": "PBXResourcesBuildPhase"}
for name, target in targets.items():
    package_products, link = [], []
    for member in target.get("package-product-members", []):
        product = member["product-name"]
        ref = add(uid(name, "product", product), "XCSwiftPackageProductDependency",
                  package=packages[member["package"]], productName=product)
        package_products.append(ref)
        link.append(add(uid(name, "link", product), "PBXBuildFile", productRef=ref))
    phases = []
    for phase in target["build-phases"]:
        if isinstance(phase, str):
            phases.append(add(uid(name, phase), PHASES[phase], buildActionMask="2147483647",
                              files=link if phase == "frameworks" else [],
                              runOnlyForDeploymentPostprocessing="0"))
            continue
        assert phase["kind"] == "copy" and phase["bundle-base-path"] == "plugins-directory", phase
        files = [add(uid(name, "embed", product), "PBXBuildFile", fileRef=item["id"],
                     settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]})
                 for product, item in products.items()
                 if any(m["build-phase"] == f"{name}/copy/{phase['name']}"
                        for m in item.get("target-membership", []))]
        assert files, "nothing to embed"
        phases.append(add(uid(name, phase["name"]), "PBXCopyFilesBuildPhase",
                          buildActionMask="2147483647", dstPath="", dstSubfolderSpec="13",
                          files=files, name=phase["name"], runOnlyForDeploymentPostprocessing="0"))
    dependencies = []
    for other in target.get("dependencies", []):
        proxy = add(uid(name, "proxy", other), "PBXContainerItemProxy", containerPortal=root,
                    proxyType="1", remoteGlobalIDString=targets[other]["id"], remoteInfo=other)
        dependencies.append(add(uid(name, "dependency", other), "PBXTargetDependency",
                                target=targets[other]["id"], targetProxy=proxy))
    product = target["product"].split("/", 1)[1]
    add(target["id"], "PBXNativeTarget", name=name, productName=name,
        productType="com.apple.product-type." + target["product-type"],
        productReference=products[product]["id"], buildPhases=phases, buildRules=[],
        buildConfigurationList=config_list(name, target["build-settings"]),
        dependencies=dependencies, packageProductDependencies=package_products,
        fileSystemSynchronizedGroups=[uid("folder", p) for p, e in folders.items()
                                      if name in e["target-membership"]])

languages = project["localizations"]
add(root, "PBXProject", buildConfigurationList=config_list("project", project["build-settings"]),
    attributes={"BuildIndependentTargetsInParallel": "1",
                "LastUpgradeCheck": project["last-upgrade"].replace(".", "") + "0",
                "LastSwiftUpdateCheck": project["last-swift-update"].replace(".", "") + "0"},
    developmentRegion=languages["development"],
    knownRegions=[languages["development"], *languages["supported"]],
    hasScannedForEncodings="0", mainGroup=main_group, minimizedProjectReferenceProxies="1",
    packageReferences=list(packages.values()), preferredProjectObjectVersion="77",
    productRefGroup=products_group, projectDirPath="", projectRoot="",
    targets=[t["id"] for t in targets.values()])


def write(value, indent=1):
    pad = "\t" * indent
    if isinstance(value, dict):
        rows = "".join(f"{pad}{write(k)} = {write(v, indent + 1)};\n" for k, v in value.items())
        return "{\n" + rows + "\t" * (indent - 1) + "}"
    if isinstance(value, list):
        rows = "".join(f"{pad}{write(v, indent + 1)},\n" for v in value)
        return "(\n" + rows + "\t" * (indent - 1) + ")"
    return '"' + str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


result = {"archiveVersion": "1", "classes": {}, "objectVersion": "77",
          "objects": objects, "rootObject": root}
(bundle / "project.pbxproj").write_text("// !$*UTF8*$!\n" + write(result) + "\n", encoding="utf-8")
print(f"Wrote {bundle / 'project.pbxproj'} with {len(objects)} objects")
