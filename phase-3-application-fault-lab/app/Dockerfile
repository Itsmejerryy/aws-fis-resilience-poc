FROM python:3.12-slim
WORKDIR /lab
COPY app/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app/ /lab/app/
COPY scripts/ /lab/scripts/
COPY tests/ /lab/tests/
COPY infrastructure/control_steps.py infrastructure/control-document.yaml /lab/infrastructure/
COPY kit/ /lab/kit/
ENV PYTHONUNBUFFERED=1
EXPOSE 8080
CMD ["gunicorn", "--chdir", "/lab/app", "--config", "/lab/app/gunicorn.conf.py", "app:app"]
