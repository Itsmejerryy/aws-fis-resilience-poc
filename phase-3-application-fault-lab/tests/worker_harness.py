"""TEST ONLY: real app/Gunicorn hooks, mocked external DB/Redis adapters.

This establishes worker propagation, not real PostgreSQL/Redis connectivity.
The Compose setup script separately checks real dependency connectivity.
"""
from unittest.mock import MagicMock
import app as application

application.psycopg2.connect = MagicMock()
application.redis.Redis = MagicMock()
app = application.app
