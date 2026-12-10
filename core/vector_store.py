from __future__ import annotations
import json
from pathlib import Path
from typing import List, Tuple, Dict, Any

import faiss
import numpy as np

from config import cfg
from core.document_processor import Chunk
from core.embeddings import get_embedding_model

METADATA_FILE = "metadata.json"
# Files written by versions before v0.04. They are never loaded; the index is rebuilt instead.
LEGACY_PICKLES = ("metadata.pkl", "bm25.pkl")


def index_exists(directory: Path | str) -> bool:
    """True when the directory holds an index in the current (JSON) format."""
    directory = Path(directory)
    return (directory / "faiss.index").exists() and (directory / METADATA_FILE).exists()


class FAISSVectorStore:
    def __init__(self, dim: int = cfg.embedding_dim):
        self.dim = dim
        self.index = faiss.IndexFlatIP(dim)   # cosine (vectors are L2-normalised)
        self.metadata: List[Dict[str, Any]] = []
        self.texts: List[str] = []

    def add_chunks(self, chunks: List[Chunk], batch_size: int = 128, show_progress: bool = True) -> None:
        model = get_embedding_model()
        texts = [c.text for c in chunks]
        from tqdm import tqdm
        for start in tqdm(range(0, len(texts), batch_size), desc="Indexing", disable=not show_progress):
            batch = texts[start: start + batch_size]
            vecs = model.embed(batch)
            self.index.add(vecs)
            for i, c in enumerate(chunks[start: start + batch_size]):
                self.texts.append(c.text)
                self.metadata.append({**c.metadata, "chunk_id": c.chunk_id, "text": c.text})

    def search(self, query: str, top_k: int = cfg.top_k_dense) -> List[Dict[str, Any]]:
        return self.search_vector(get_embedding_model().embed_one(query), top_k=top_k)

    def search_vector(self, q_vec: np.ndarray, top_k: int = cfg.top_k_dense) -> List[Dict[str, Any]]:
        """Search with a question that is already embedded, so callers can reuse the vector."""
        k = min(top_k, self.index.ntotal)
        if k == 0:
            return []
        scores, indices = self.index.search(np.asarray(q_vec, dtype=np.float32).reshape(1, -1), k)
        results = []
        for score, idx in zip(scores[0], indices[0]):
            if idx == -1:
                continue
            entry = dict(self.metadata[idx])
            entry["dense_score"] = float(score)
            entry["rank_dense"] = len(results) + 1
            results.append(entry)
        return results

    def vectors_for(self, chunk_ids: List[str]) -> np.ndarray:
        """Stored (L2-normalised) vectors of the given passages, in the same order.

        Reading them back from the index avoids embedding the passages again.
        """
        rows = {m["chunk_id"]: i for i, m in enumerate(self.metadata)}
        return np.vstack([self.index.reconstruct(rows[cid]) for cid in chunk_ids]).astype(np.float32)

    def save(self, directory: Path | str) -> None:
        directory = Path(directory)
        directory.mkdir(parents=True, exist_ok=True)
        faiss.write_index(self.index, str(directory / "faiss.index"))
        # JSON, never pickle (PRE-20): loading a pickle runs code from the file.
        (directory / METADATA_FILE).write_text(json.dumps({"version": 1, "metadata": self.metadata}))

    def load(self, directory: Path | str) -> None:
        directory = Path(directory)
        data = json.loads((directory / METADATA_FILE).read_text())
        self.index = faiss.read_index(str(directory / "faiss.index"))
        self.metadata = data["metadata"]
        self.texts = [m["text"] for m in self.metadata]

    @property
    def total_chunks(self) -> int:
        return self.index.ntotal