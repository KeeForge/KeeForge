# OSS Scanner build image. The scanner builds this with the repository as context and analyses it offline.
# The apps need Xcode, so this builds what Linux can: the Swift packages that avoid Apple-only frameworks,
# and the browser extension's Node tests. Every package's dependencies are fetched so their sources are present.
FROM node:22-bookworm-slim AS node

FROM swift:6.2-bookworm
COPY --from=node /usr/local/bin/node /usr/local/bin/node

COPY . /src
WORKDIR /src

RUN set -e; for package in Packages/*/; do swift package --package-path "$package" resolve; done

# KDBXKit, KDBXXML, OneTimeCodes and RemoteFileTransports import CryptoKit, CommonCrypto, Security or Network.
RUN set -e; for package in Packages/SiteMatching Vendor/KeeForgeTwofish; do \
      swift build --package-path "$package" --build-tests -Xswiftc -g; \
    done

RUN (swift test --package-path Packages/SiteMatching --skip-build || echo "WARNING: SiteMatching tests failed") \
    && (cd BrowserExtension && node --test || echo "WARNING: browser extension tests failed")
