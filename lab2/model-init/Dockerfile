FROM curlimages/curl:8.23.0

# volume унаследует владельца каталога, иначе curl_user не сможет писать
USER 0
RUN mkdir -p /models && chown 100:101 /models
COPY --chmod=755 download-model.sh /usr/local/bin/download-model.sh
USER 100:101

ENTRYPOINT ["/usr/local/bin/download-model.sh"]
