# CARRERA: overlay image = official Chatwoot CE image of the same tag + the fork's own Ruby files.
# Our changes are backend-only (no assets), so rebuilding the whole image from docker/Dockerfile is not
# needed; this keeps the deployed bits identical to upstream except for the files listed in overlay/.
ARG BASE_IMAGE=chatwoot/chatwoot:v4.20.3-ce
FROM ${BASE_IMAGE}
ARG BASE_IMAGE
COPY overlay/ /app/
ARG CARRERA_REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/peru-activa/chatwoot" \
      org.opencontainers.image.revision="${CARRERA_REVISION}" \
      haus.carrera.base-image="${BASE_IMAGE}"
