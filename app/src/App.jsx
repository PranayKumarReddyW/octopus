import { useState } from 'react';

export default function App() {
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [message, setMessage] = useState('');
  const [submitted, setSubmitted] = useState(null);

  function handleSubmit(event) {
    event.preventDefault();
    setSubmitted({ name: name.trim(), email: email.trim(), message: message.trim() });
    setName('');
    setEmail('');
    setMessage('');
  }

  return (
    <main className="container">
      <h1>Contact Uss</h1>

      {submitted && (
        <div role="status" className="success" data-testid="success-message">
          Thank you, {submitted.name}! Your message has been received.
        </div>
      )}

      <form onSubmit={handleSubmit} className="form">
        <label htmlFor="name">
          Name
          <input
            id="name"
            name="name"
            type="text"
            required
            placeholder="Jane Doe"
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
        </label>

        <label htmlFor="email">
          Email
          <input
            id="email"
            name="email"
            type="email"
            required
            placeholder="jane@example.com"
            value={email}
            onChange={(e) => setEmail(e.target.value)}
          />
        </label>

        <label htmlFor="message">
          Message
          <textarea
            id="message"
            name="message"
            rows={4}
            required
            placeholder="Write your message..."
            value={message}
            onChange={(e) => setMessage(e.target.value)}
          />
        </label>

        <button type="submit">Submit</button>
      </form>
    </main>
  );
}
