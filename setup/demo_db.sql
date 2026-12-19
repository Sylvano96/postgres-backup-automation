-- Demo data for testing backup.sh.

CREATE TABLE IF NOT EXISTS clients (
    id SERIAL PRIMARY KEY,
    nom TEXT NOT NULL,
    email TEXT UNIQUE NOT NULL
);

CREATE TABLE IF NOT EXISTS commandes (
    id SERIAL PRIMARY KEY,
    client_id INT REFERENCES clients(id),
    montant NUMERIC(10,2),
    date_commande TIMESTAMP DEFAULT now()
);

INSERT INTO clients (nom, email) VALUES
    ('Alice Martin', 'alice@exemple.fr'),
    ('Karim Benali', 'karim@exemple.fr'),
    ('Sophie Durand', 'sophie@exemple.fr')
ON CONFLICT DO NOTHING;

INSERT INTO commandes (client_id, montant) VALUES (1, 49.90), (2, 120.00), (3, 15.50);
